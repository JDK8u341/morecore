// SPDX-License-Identifier: GPL-2.0
// MoreCore PL Linux driver, built-in or external. HP0 is reserved, cached RAM.
// This platform has no hardware snooping between the ARM and RV32 caches.
#include <linux/bitmap.h>
#include <linux/blk-mq.h>
#include <linux/etherdevice.h>
#include <linux/if_vlan.h>
#include <linux/highmem.h>
#include <linux/io.h>
#include <linux/irqdomain.h>
#include <linux/interrupt.h>
#include <linux/kthread.h>
#include <linux/ktime.h>
#include <linux/miscdevice.h>
#include <linux/mm.h>
#include <linux/module.h>
#include <linux/of_address.h>
#include <linux/random.h>
#include <linux/delay.h>
#include <linux/uaccess.h>
#include <linux/virtio_net.h>
#include <asm/irq.h>
#include <linux/smp.h>
#include <asm/sbi.h>
#include "mc_platform.h"

static u8 *ram;
static struct mc_info info;

#ifndef MODULE
/* Only the tuned kernel calls this hook, and only for an unexposed
 * anonymous page that belongs exclusively to the allocating task.
 * FID 2 is side-effect free. The HP0 driver on stock Linux never
 * registers an allocator hook. */
static bool clear_capable __ro_after_init;
static bool software_zero;
module_param(software_zero, bool, 0644);
MODULE_PARM_DESC(software_zero, "Force ordinary software clearing of anonymous pages");
static DEFINE_PER_CPU(unsigned long, mc_cleared);

static int mc_cleared_get(char *buffer, const struct kernel_param *kp)
{
    unsigned int cpu;
    u64 count = 0;

    for_each_possible_cpu(cpu)
        count += READ_ONCE(per_cpu(mc_cleared, cpu));
    return scnprintf(buffer, PAGE_SIZE, "%llu\n", count);
}

static const struct kernel_param_ops mc_cleared_ops = {
    .get = mc_cleared_get,
};
module_param_cb(cleared_pages, &mc_cleared_ops, NULL, 0444);
MODULE_PARM_DESC(cleared_pages, "Anonymous pages cleared by the PL coherence engine");

static bool mc_zero_page(struct page *page)
{
    phys_addr_t pa = page_to_phys(page);
    struct sbiret ret;

    /* Reject a possible alias before narrowing to a single RV32 word. */
    if (pa < 0x80400000ULL || pa >= 0xb4000000ULL ||
        (pa >= MC_PL_BASE && pa < MC_RAM_HIGH))
        return false;
    mb();
    ret = sbi_ecall(MC_SBI_SYNC, 1, (unsigned long)pa, 0, 0, 0, 0, 0);
    mb();
    return !ret.error;
}

bool mc_try_zero_page(struct page *page);
bool mc_try_zero_page(struct page *page)
{
    if (!clear_capable || READ_ONCE(software_zero) || !mc_zero_page(page))
        return false;
    this_cpu_inc(mc_cleared);
    return true;
}

static void __init mc_probe_clear(void)
{
    struct sbiret ret = sbi_ecall(MC_SBI_SYNC, 2, 0, 0, 0, 0, 0, 0);
    struct page *page;
    void *ptr;

    if (ret.error || ret.value != PAGE_SIZE)
        return;
    page = alloc_page(GFP_KERNEL);
    if (!page)
        return;
    ptr = page_address(page);
    memset(ptr, 0xa5, PAGE_SIZE);
    if (mc_zero_page(page) && !memchr_inv(ptr, 0, PAGE_SIZE)) {
        clear_capable = true;
        pr_info("morecore: anonymous page clear self-test passed\n");
    } else {
        pr_warn("morecore: page clear test failed, using software\n");
    }
    __free_page(page);
}
#endif

/* No dirty alias may survive a change of owner. SBI probes every hart,
 * drains the owner and waits for HP0 B. Limit each grant to one page. */
static void mc_sync(u32 off, u32 bytes)
{
    u32 end = ALIGN(off + bytes, MC_LINE);
    off = round_down(off, MC_LINE);
    mb();
    while (off < end) {
        u32 n = min(end - off, (u32)PAGE_SIZE - offset_in_page(off));
        struct sbiret ret = sbi_ecall(MC_SBI_SYNC, 0, MC_PL_BASE + off,
                                      n / MC_LINE - 1, 0, 0, 0, 0);
        BUG_ON(ret.error);
        off += n;
    }
    mb();
}

static u32 mc_poll(u32 off)
{
    mc_sync(off, MC_LINE);
    return READ_ONCE(*(u32 *)(ram + off));
}

static void mc_publish(u32 off, u32 value)
{
    WRITE_ONCE(*(u32 *)(ram + off), value);
    mc_sync(off, MC_LINE);
}

struct mc_channel {
    u32 seq;
    bool failed;
};
static struct mc_channel disk, jobs;

/* Each channel has exactly one producer. Do not reuse a timed-out
 * transaction's buffers for a newer request. */
static int mc_call(struct mc_channel *ch, u32 slot, u32 op, u32 pos, u32 len, u32 *result)
{
    u32 desc = slot == MC_DISK_REQ ? MC_DISK_DESC : MC_JOB_DESC;
    struct mc_request *req = (void *)(ram + desc);
    struct mc_response *ack = (void *)(ram + slot + MC_LINE);
    unsigned long timeout = jiffies + 15 * HZ;
    u64 quick = 0;

    if (ch->failed)
        return -ENOLINK;
    req->op = op;
    req->offset = pos;
    req->len = len;
    /* HP0 can make the first beat visible before the rest of a line. */
    mc_sync(desc, MC_LINE);
    mc_publish(slot, ++ch->seq);
    /* Small sums/transforms may finish within one scheduler round trip.
     * Bound the wait and always yield to a runnable task or slow I/O. */
    if ((op == MC_SUM || op == MC_INVERT || op == MC_WALL) && len <= PAGE_SIZE)
        quick = ktime_get_ns() + 120 * NSEC_PER_USEC;
    while (mc_poll(slot + MC_LINE) != ch->seq) {
        if (quick && !need_resched() && ktime_get_ns() < quick) {
            cpu_relax();
            continue;
        }
        quick = 0;
        if (time_after(jiffies, timeout)) {
            pr_err("morecore: PS timeout on channel %#x, offline\n", slot);
            ch->failed = true;
            return -ETIMEDOUT;
        }
        usleep_range(60, 150);
    }
    if (result)
        *result = READ_ONCE(ack->result);
    return READ_ONCE(ack->error) ? -EIO : 0;
}

/* The fixed staging area is never exported to user mappings. Requests
 * run in order, including cache flushes and force-unit-access writes. */
static struct blk_mq_tag_set tags;
static struct workqueue_struct *io_wq;
static void mc_io(struct work_struct *work)
{
    struct request *rq = blk_mq_rq_from_pdu(work);
    struct req_iterator iter;
    struct bio_vec bv;
    u32 len = blk_rq_bytes(rq), off = MC_DISK_DATA;
    u32 op;
    int rc = -EIO;

    switch (req_op(rq)) {
    case REQ_OP_FLUSH:
        rc = mc_call(&disk, MC_DISK_REQ, MC_FLUSH, 0, 0, NULL);
        goto done;
    case REQ_OP_READ:
        op = MC_READ;
        break;
    case REQ_OP_WRITE:
        op = (rq->cmd_flags & REQ_FUA) ? MC_FUA : MC_WRITE;
        break;
    default:
        rc = -EOPNOTSUPP;
        goto done;
    }
    if (disk.failed || !len || len > MC_DISK_LIMIT || !IS_ALIGNED(len, 512) ||
        blk_rq_pos(rq) + (len >> 9) > info.sectors)
        goto done;
    if (op != MC_READ) {
        rq_for_each_segment(bv, rq, iter) {
            void *p = kmap_local_page(bv.bv_page);
            memcpy(ram + off, p + bv.bv_offset, bv.bv_len);
            kunmap_local(p);
            off += bv.bv_len;
        }
        mc_sync(MC_DISK_DATA, len);
    }
    rc = mc_call(&disk, MC_DISK_REQ, op, blk_rq_pos(rq), len, NULL);
    if (!rc && op == MC_READ) {
        mc_sync(MC_DISK_DATA, len);
        rq_for_each_segment(bv, rq, iter) {
            void *p = kmap_local_page(bv.bv_page);
            memcpy(p + bv.bv_offset, ram + off, bv.bv_len);
            kunmap_local(p);
            off += bv.bv_len;
        }
    }
done:
    blk_mq_end_request(rq, errno_to_blk_status(rc));
}

static blk_status_t mc_queue(struct blk_mq_hw_ctx *ctx, const struct blk_mq_queue_data *bd)
{
    struct work_struct *work = blk_mq_rq_to_pdu(bd->rq);
    blk_mq_start_request(bd->rq);
    INIT_WORK(work, mc_io);
    queue_work(io_wq, work);
    return BLK_STS_OK;
}

static const struct blk_mq_ops mc_ops = { .queue_rq = mc_queue };
static const struct block_device_operations mc_bops = { .owner = THIS_MODULE };

static int __init mc_disk_init(void)
{
    struct gendisk *gd;
    int rc, major;
    io_wq = alloc_ordered_workqueue("mcdisk", WQ_MEM_RECLAIM);
    if (!io_wq)
        return -ENOMEM;
    tags.ops = &mc_ops;
    tags.nr_hw_queues = 1;
    tags.queue_depth = 16;
    tags.cmd_size = sizeof(struct work_struct);
    tags.numa_node = NUMA_NO_NODE;
    rc = blk_mq_alloc_tag_set(&tags);
    if (rc)
        goto destroy;
    major = register_blkdev(0, "mcdisk");
    if (major < 0) {
        rc = major;
        goto free_tags;
    }
    gd = blk_mq_alloc_disk(&tags, NULL);
    if (IS_ERR(gd)) {
        rc = PTR_ERR(gd);
        goto unreg;
    }
    gd->major = major;
    gd->minors = 1;
    gd->flags |= GENHD_FL_NO_PART;
    gd->fops = &mc_bops;
    strscpy(gd->disk_name, "mcd0", DISK_NAME_LEN);
    blk_queue_max_hw_sectors(gd->queue, MC_DISK_LIMIT >> 9);
    blk_queue_physical_block_size(gd->queue, PAGE_SIZE);
    blk_queue_write_cache(gd->queue, true, true);
    set_capacity(gd, info.sectors);
    rc = add_disk(gd);
    if (!rc)
        return 0;
    put_disk(gd);
unreg:
    unregister_blkdev(major, "mcdisk");
free_tags:
    blk_mq_free_tag_set(&tags);
destroy:
    destroy_workqueue(io_wq);
    return rc;
}

/* Two independent virtual Ethernet ports share a pair of SPSC rings.
 * Port 0 is a private PS TAP. Port 1 is the guest's LAN MAC. */
static struct net_device *ports[2];
static DEFINE_SPINLOCK(tx_lock);
static u32 tx_head, tx_tail, rx_tail;
static DECLARE_WAIT_QUEUE_HEAD(event_queue);
static atomic_t pending_event = ATOMIC_INIT(0);
static DEFINE_PER_CPU(unsigned int, irq_count);
static unsigned int event_irq;
static DECLARE_WAIT_QUEUE_HEAD(worker_queue);
static struct mc_file *worker_owner;
static u32 worker_seq, worker_ack;

static void mc_wake(void)
{
    atomic_set(&pending_event, 1);
    wake_up(&event_queue);
}

static irqreturn_t mc_event(int irq, void *id)
{
    this_cpu_inc(irq_count);
    mc_wake();
    return IRQ_HANDLED;
}

static void mc_enable_event(void *arg)
{
    enable_percpu_irq(event_irq, IRQ_TYPE_NONE);
}

static int __init mc_irq_init(void)
{
    struct irq_domain *domain;
    /* The fabric interrupt targets physical hart zero. Use exported
     * OF interfaces so the same driver can load on unmodified Linux. */
    struct device_node *np = of_find_node_by_path("/cpus/cpu@0");
    int rc, cpu;
    if (!np)
        return -ENODEV;
    cpu = of_cpu_node_to_id(np);
    of_node_put(np);
    if (cpu < 0 || !cpu_online(cpu))
        return -ENODEV;
    domain = irq_find_matching_fwnode(riscv_get_intc_hwnode(), DOMAIN_BUS_ANY);
    if (!domain || irq_find_mapping(domain, RV_IRQ_EXT))
        return -EBUSY;
    event_irq = irq_create_mapping(domain, RV_IRQ_EXT);
    if (!event_irq)
        return -ENODEV;
    rc = request_percpu_irq(event_irq, mc_event, "mc-ps", &irq_count);
    if (rc)
        goto fail;
    rc = smp_call_function_single(cpu, mc_enable_event, NULL, 1);
    if (!rc)
        return 0;
    free_percpu_irq(event_irq, &irq_count);
fail:
    irq_dispose_mapping(event_irq);
    event_irq = 0;
    return rc;
}

/* ndo_open/stop are serialized by RTNL. Keep initial TAP and LAN
 * broadcasts queued on the PS until the guest endpoint can receive. */
static u32 port_mask;

static int mc_up(struct net_device *dev)
{
    netif_start_queue(dev);
    port_mask |= BIT(dev == ports[1]);
    mc_publish(MC_NET_UP, port_mask);
    return 0;
}

static int mc_down(struct net_device *dev)
{
    port_mask &= ~BIT(dev == ports[1]);
    mc_publish(MC_NET_UP, port_mask);
    netif_stop_queue(dev);
    return 0;
}

static netdev_tx_t mc_xmit(struct sk_buff *skb, struct net_device *dev)
{
    u32 off, span;
    struct mc_frame *f;
    struct virtio_net_hdr hdr;

    if (unlikely(skb->len < ETH_HLEN || skb->len > MC_TX_GSO ||
                 (!skb_is_gso(skb) && skb->len > dev->mtu + ETH_HLEN + VLAN_HLEN) ||
                 virtio_net_hdr_from_skb(skb, &hdr, true, false, 0))) {
        dev->stats.tx_dropped++;
        dev_kfree_skb_any(skb);
        return NETDEV_TX_OK;
    }
    span = MC_TX_SPAN(skb->len);
    spin_lock_bh(&tx_lock);
    if (tx_head - tx_tail > MC_SLOTS - span) {
        tx_tail = mc_poll(MC_NET_TX_ACK);
        if (tx_head - tx_tail > MC_SLOTS - span) {
            netif_stop_queue(dev);
            spin_unlock_bh(&tx_lock);
            mc_wake();
            return NETDEV_TX_BUSY;
        }
    }
    off = MC_TX_DATA + (tx_head % MC_SLOTS) * MC_SLOT;
    f = (void *)(ram + off);
    if (skb_copy_bits(skb, 0, f->data, skb->len)) {
        dev->stats.tx_dropped++;
    } else {
        f->len = skb->len;
        f->port = (dev == ports[1]);
        memcpy(f->vnet, &hdr, sizeof(hdr));
        mc_sync(off, MC_TX_HEADER + skb->len);
        tx_head += span;
        mc_publish(MC_NET_TX, tx_head);
        dev->stats.tx_packets++;
        dev->stats.tx_bytes += skb->len;
    }
    spin_unlock_bh(&tx_lock);
    dev_kfree_skb_any(skb);
    return NETDEV_TX_OK;
}

static const struct net_device_ops mc_net_ops = {
    .ndo_open = mc_up,
    .ndo_stop = mc_down,
    .ndo_start_xmit = mc_xmit,
};

static u32 mc_receive(u32 off, u32 available)
{
    struct mc_rx_frame *f = (void *)(ram + off);
    struct net_device *dev;
    struct sk_buff *skb;
    struct virtio_net_hdr hdr;
    u16 port;
    u32 len, span;

    BUILD_BUG_ON(sizeof(hdr) != sizeof(f->vnet));
    mc_sync(off, MC_LINE);
    port = READ_ONCE(f->port);
    len = READ_ONCE(f->len);
    if (len > MC_RX_LIMIT || MC_SPAN(len) > available)
        return 0;
    span = MC_SPAN(len);
    if (port >= ARRAY_SIZE(ports) || !ports[port])
        return span;
    dev = ports[port];
    memcpy(&hdr, f->vnet, sizeof(hdr));
    if (!netif_running(dev) || len < ETH_HLEN || (len > dev->mtu + ETH_HLEN + VLAN_HLEN && !hdr.gso_type))
        goto drop;
    if (MC_RX_HEADER + len > MC_LINE)
        mc_sync(off + MC_LINE, MC_RX_HEADER + len - MC_LINE);
    skb = netdev_alloc_skb_ip_align(dev, len);
    if (!skb)
        goto drop;
    skb_put_data(skb, f->data, len);
    if (virtio_net_hdr_to_skb(skb, &hdr, true)) {
        kfree_skb(skb);
        goto drop;
    }
    if (hdr.flags & VIRTIO_NET_HDR_F_DATA_VALID)
        skb->ip_summed = CHECKSUM_UNNECESSARY;
    skb->protocol = eth_type_trans(skb, dev);
    dev->stats.rx_packets++;
    dev->stats.rx_bytes += len;
    netif_rx(skb);
    return span;
drop:
    dev->stats.rx_dropped++;
    return span;
}

/* Limit the number of RX strides before running pending softirqs.
 * Large GSO frames already amortize the delivery cost. */
static unsigned int rx_batch = 4;
module_param(rx_batch, uint, 0644);
MODULE_PARM_DESC(rx_batch, "Receive batch in 16 KiB strides, clamped to 1..8");

static int mc_rx_thread(void *arg)
{
    unsigned int idle = 0;
    while (!kthread_should_stop()) {
        u32 head = mc_poll(MC_NET_RX);
        unsigned int i;
        bool progress = head != rx_tail, blocked = false;
        if (READ_ONCE(worker_owner)) {
            u32 seq = mc_poll(MC_WORK_SEQ);
            if (seq != READ_ONCE(worker_seq)) {
                smp_store_release(&worker_seq, seq);
                wake_up_interruptible(&worker_queue);
            }
        }
        if (head - rx_tail > MC_SLOTS) {
            pr_err("morecore: invalid RX index, stopping guest network\n");
            return -EIO;
        }
        while (rx_tail != head) {
            u32 first = rx_tail;
            u32 batch = clamp(READ_ONCE(rx_batch), 1U, 8U);
            u32 span;

            local_bh_disable();
            do {
                span = mc_receive(MC_RX_DATA + (rx_tail % MC_SLOTS) * MC_RX_STRIDE,
                                  head - rx_tail);
                rx_tail += span;
            } while (span && rx_tail != head && rx_tail - first < batch);
            local_bh_enable();
            if (!span) {
                pr_err("morecore: invalid RX length, stopping guest network\n");
                return -EIO;
            }
        }
        if (progress)
            mc_publish(MC_NET_RX_ACK, rx_tail);
        for (i = 0; i < ARRAY_SIZE(ports); i++) {
            struct net_device *dev = ports[i];
            if (dev && netif_running(dev) && netif_queue_stopped(dev)) {
                spin_lock_bh(&tx_lock);
                tx_tail = mc_poll(MC_NET_TX_ACK);
                /* Wait for enough room for any legal frame. Both ports
                 * share one counter, including a wrap at 2^32. */
                if (tx_head - tx_tail <= MC_SLOTS - MC_TX_SPAN(MC_TX_GSO))
                    netif_wake_queue(dev);
                else
                    blocked = true;
                spin_unlock_bh(&tx_lock);
            }
        }
        if (progress) {
            idle = 0;
            cond_resched();
        } else if (event_irq && !blocked) {
            /* A low-rate watchdog also recovers a missed notification. */
            wait_event_timeout(event_queue, atomic_xchg(&pending_event, 0), HZ);
        } else if (idle < 12 || blocked) {
            idle++;
            usleep_range(60, 120);
        } else {
            usleep_range(8000, 12000);
        }
    }
    return 0;
}

static int __init mc_net_init(void)
{
    u8 addr[ETH_ALEN];
    int i, rc;
    struct task_struct *thread;
    BUILD_BUG_ON(offsetof(struct mc_frame, data) != MC_TX_HEADER);
    BUILD_BUG_ON(sizeof(struct virtio_net_hdr) != sizeof(((struct mc_frame *)0)->vnet));
    BUILD_BUG_ON(MC_TX_SPAN(MC_TX_GSO) > MC_SLOTS);
    BUILD_BUG_ON(MC_TX_DATA + (MC_SLOTS-1)*MC_SLOT + sizeof(struct mc_frame) > MC_DISK_DATA);
    BUILD_BUG_ON(MC_RX_DATA + (MC_SLOTS-1)*MC_RX_STRIDE + sizeof(struct mc_rx_frame) > MC_RESERVED);
    BUILD_BUG_ON(offsetof(struct mc_rx_frame, data) != MC_RX_HEADER);
    BUILD_BUG_ON((MC_TX_HEADER + ETH_HLEN) % 4 || (MC_RX_HEADER + ETH_HLEN) % 4);
    for (i = 0; i < ARRAY_SIZE(ports); i++) {
        struct net_device *dev;
        if (i && !(info.features & MC_F_LAN))
            break;
        dev = alloc_etherdev(0);
        if (!dev) {
            rc = -ENOMEM;
            goto fail;
        }
        ether_addr_copy(addr, info.mac);
        if (!i)
            addr[5] ^= 0x80;
        eth_hw_addr_set(dev, addr);
        strscpy(dev->name, i ? "eth%d" : "mc%d", IFNAMSIZ);
        dev->netdev_ops = &mc_net_ops;
        if (info.features & (i ? MC_F_LAN_VNET : MC_F_TAP_VNET)) {
            /* Both peers understand the 10-byte Linux VNET prefix.
             * The PS handles the transport checksum and segmentation. */
            dev->hw_features |= NETIF_F_SG | NETIF_F_HW_CSUM | NETIF_F_TSO |
                                NETIF_F_TSO6 | NETIF_F_TSO_ECN;
            dev->features |= dev->hw_features;
        }
        dev->max_mtu = i ? ETH_DATA_LEN : MC_PRIVATE_MTU;
        dev->mtu = dev->max_mtu;
        rc = register_netdev(dev);
        if (rc) {
            free_netdev(dev);
            goto fail;
        }
        ports[i] = dev;
    }
    if (info.features & MC_F_IRQ) {
        rc = mc_irq_init();
        if (rc)
            pr_warn("morecore: event IRQ unavailable (%d), using polling\n", rc);
    }
    thread = kthread_run(mc_rx_thread, NULL, "mc-rx");
    if (!IS_ERR(thread))
        return 0;
    rc = PTR_ERR(thread);
fail:
    while (--i >= 0) {
        unregister_netdev(ports[i]);
        free_netdev(ports[i]);
        ports[i] = NULL;
    }
    return rc;
}

/* File references, including the VMA's reference, keep the allocation
 * busy. Reservations are disjoint, page-granular and never overlap I/O. */
static DECLARE_BITMAP(used, MC_MAX_MIB * MC_MIB / PAGE_SIZE);
static DEFINE_MUTEX(pool_lock);
static DEFINE_MUTEX(job_lock);

struct mc_file {
    struct mutex lock;
    struct mc_buffer buf;
    bool quarantined, mapped, working;
};

/* One PL daemon owns this channel. The separate job channel remains
 * usable for normal PL clients (including zeroing a new allocation). */
static void mc_reply(const struct mc_completion *reply)
{
    memcpy(ram + MC_WORK_REPLY, reply, sizeof(*reply));
    mc_sync(MC_WORK_REPLY, MC_LINE);
    mc_publish(MC_WORK_ACK, worker_ack);
}

static long mc_wait(struct mc_file *f, void __user *p)
{
    struct mc_file *owner;
    int rc;

    if (f->working || f->buf.bytes)
        return -EBUSY;
    owner = cmpxchg(&worker_owner, NULL, f);
    if (owner && owner != f)
        return -EBUSY;
    if (!owner) {
        mc_publish(MC_WORK_READY, MC_MAGIC);
        mc_wake();
    }
    rc = wait_event_interruptible(worker_queue, smp_load_acquire(&worker_seq) != worker_ack);
    if (rc)
        return rc;
    mc_sync(MC_WORK_DESC, MC_LINE);
    if (copy_to_user(p, ram + MC_WORK_DESC, sizeof(struct mc_task)))
        return -EFAULT;
    worker_ack = READ_ONCE(worker_seq);
    f->working = true;
    return 0;
}

static int mc_open(struct inode *inode, struct file *file)
{
    struct mc_file *f = kzalloc(sizeof(*f), GFP_KERNEL);
    if (!f)
        return -ENOMEM;
    mutex_init(&f->lock);
    file->private_data = f;
    return 0;
}

static void mc_free(struct mc_file *f)
{
    if (f->buf.bytes && !f->quarantined) {
        /* Never hand another fd a dirty private cache line. */
        if (f->mapped)
            mc_sync(f->buf.offset, f->buf.bytes);
        mutex_lock(&pool_lock);
        bitmap_clear(used, f->buf.offset >> PAGE_SHIFT, f->buf.bytes >> PAGE_SHIFT);
        mutex_unlock(&pool_lock);
        f->buf.bytes = 0;
    }
}

static int mc_release(struct inode *inode, struct file *file)
{
    struct mc_file *f = file->private_data;
    if (READ_ONCE(worker_owner) == f) {
        struct mc_completion error = { .error = EPIPE };
        mc_publish(MC_WORK_READY, 0);
        if (f->working)
            mc_reply(&error);
        smp_store_release(&worker_owner, NULL);
    }
    mc_free(f);
    kfree(f);
    return 0;
}

static long mc_ioctl_locked(struct mc_file *f, unsigned int cmd, void __user *p)
{
    struct mc_buffer b;
    struct mc_range range;
    struct mc_job job;
    u32 start, pages, limit = info.bytes >> PAGE_SHIFT;
    int rc;

    switch (cmd) {
    case MC_WAIT:
        return mc_wait(f, p);
    case MC_READ_CLOCK: {
        struct mc_wall stamp = { .sec = info.time_sec };
        struct mc_response *ack = (void *)(ram + MC_JOB_ACK);

        if (info.features & MC_F_CLOCK) {
            mutex_lock(&job_lock);
            rc = mc_call(&jobs, MC_JOB_REQ, MC_WALL, 0, 0, &stamp.sec);
            if (!rc) {
                stamp.nsec = READ_ONCE(ack->nsec);
                stamp.flags = READ_ONCE(ack->clock_flags);
                if (stamp.nsec >= NSEC_PER_SEC || !(stamp.flags & MC_WALL_LIVE) ||
                    (stamp.flags & ~(MC_WALL_LIVE | MC_WALL_SYNC)))
                    rc = -EPROTO;
            }
            mutex_unlock(&job_lock);
            if (rc)
                return rc;
        }
        return copy_to_user(p, &stamp, sizeof(stamp)) ? -EFAULT : 0;
    }
    case MC_COMPLETE: {
        struct mc_completion reply;
        if (!f->working || READ_ONCE(worker_owner) != f)
            return -EINVAL;
        if (copy_from_user(&reply, p, sizeof(reply)))
            return -EFAULT;
        mc_reply(&reply);
        f->working = false;
        return 0;
    }
    case MC_STATS: {
        struct mc_stats st = { .ram_mib = info.ram_mib, .shared_bytes = info.bytes,
                               .features = info.features, .irq = event_irq };
        int cpu;
        mutex_lock(&pool_lock);
        st.free_bytes = info.bytes - MC_RESERVED - (bitmap_weight(used, limit) << PAGE_SHIFT);
        mutex_unlock(&pool_lock);
        for_each_possible_cpu(cpu)
            st.events += READ_ONCE(per_cpu(irq_count, cpu));
        return copy_to_user(p, &st, sizeof(st)) ? -EFAULT : 0;
    }
    case MC_POOL:
        b.bytes = info.bytes - MC_RESERVED;
        b.offset = MC_RESERVED;
        return copy_to_user(p, &b, sizeof(b)) ? -EFAULT : 0;
    case MC_ALLOC:
        if (f->buf.bytes || READ_ONCE(worker_owner) == f)
            return -EBUSY;
        if (copy_from_user(&b, p, sizeof(b)))
            return -EFAULT;
        if (!b.bytes || b.bytes > info.bytes - MC_RESERVED)
            return -EINVAL;
        b.bytes = PAGE_ALIGN(b.bytes);
        pages = b.bytes >> PAGE_SHIFT;
        mutex_lock(&pool_lock);
        start = bitmap_find_next_zero_area(used, limit, MC_RESERVED >> PAGE_SHIFT, pages, 0);
        if (start < limit)
            bitmap_set(used, start, pages);
        mutex_unlock(&pool_lock);
        if (start >= limit)
            return -ENOMEM;
        b.offset = start << PAGE_SHIFT;
        f->buf = b;
        /* Free pages have no PL aliases. Zero locally on ARM instead of
         * fetching and then writing back each line over HP0. */
        mutex_lock(&job_lock);
        rc = mc_call(&jobs, MC_JOB_REQ, MC_ZERO, b.offset, b.bytes, NULL);
        mutex_unlock(&job_lock);
        if (rc) {
            f->quarantined = rc == -ETIMEDOUT;
            mc_free(f);
            return rc;
        }
        if (copy_to_user(p, &b, sizeof(b))) {
            mc_free(f);
            return -EFAULT;
        }
        return 0;
    case MC_SYNC:
        if (copy_from_user(&range, p, sizeof(range)))
            return -EFAULT;
        if (!range.bytes || range.offset >= f->buf.bytes ||
            range.bytes > f->buf.bytes - range.offset)
            return -EINVAL;
        mc_sync(f->buf.offset + range.offset, range.bytes);
        return 0;
    case MC_SUBMIT:
        if (copy_from_user(&job, p, sizeof(job)))
            return -EFAULT;
        if (!job.bytes || job.bytes > f->buf.bytes || !IS_ALIGNED(job.bytes, 4) ||
            (job.op != MC_SUM && job.op != MC_INVERT))
            return -EINVAL;
        mutex_lock(&job_lock);
        mc_sync(f->buf.offset, job.bytes);
        rc = mc_call(&jobs, MC_JOB_REQ, job.op, f->buf.offset, job.bytes, &job.result);
        if (rc == -ETIMEDOUT)
            f->quarantined = true;
        mutex_unlock(&job_lock);
        if (rc)
            return rc;
        return copy_to_user(p, &job, sizeof(job)) ? -EFAULT : 0;
    default:
        return -ENOTTY;
    }
}

static long mc_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
{
    struct mc_file *f = file->private_data;
    long rc;
    mutex_lock(&f->lock);
    rc = mc_ioctl_locked(f, cmd, (void __user *)arg);
    mutex_unlock(&f->lock);
    return rc;
}

static int mc_mmap(struct file *file, struct vm_area_struct *vma)
{
    struct mc_file *f = file->private_data;
    size_t n = vma->vm_end - vma->vm_start;
    int rc = -EINVAL;

    mutex_lock(&f->lock);
    if (!vma->vm_pgoff && n <= f->buf.bytes &&
        (vma->vm_flags & VM_SHARED) && !(vma->vm_flags & VM_EXEC)) {
        vm_flags_clear(vma, VM_MAYEXEC);
        vm_flags_set(vma, VM_DONTDUMP | VM_DONTEXPAND);
        rc = remap_pfn_range(vma, vma->vm_start,
                             (MC_PL_BASE + f->buf.offset) >> PAGE_SHIFT,
                             n, vma->vm_page_prot);
        if (!rc)
            f->mapped = true;
    }
    mutex_unlock(&f->lock);
    return rc;
}

static ssize_t mc_key(struct file *file, char __user *buf, size_t n, loff_t *ppos)
{
    return simple_read_from_buffer(buf, n, ppos, ram + MC_KEY, info.key_len);
}

static const struct file_operations mc_files = {
    .owner = THIS_MODULE,
    .open = mc_open,
    .release = mc_release,
    .unlocked_ioctl = mc_ioctl,
    .mmap = mc_mmap,
    .read = mc_key,
    .llseek = no_llseek,
};
static struct miscdevice mc_dev = {
    .minor = MISC_DYNAMIC_MINOR,
    .name = "mcshm",
    .fops = &mc_files,
    .mode = 0600,
};

static int __init mc_init(void)
{
    struct resource res;
    struct device_node *np = of_find_compatible_node(NULL, NULL, "morecore,hp0-v2");
    int rc;
#ifndef MODULE
    /* The PL coherence engine also works with only local RAM.
     * Its capability does not depend on attaching an HP0 device. */
    if (sbi_probe_extension(MC_SBI_SYNC) > 0)
        mc_probe_clear();
#endif
    if (!np)
        return 0;
    rc = of_address_to_resource(np, 0, &res);
    if (!of_property_read_bool(np, "no-map"))
        rc = -EINVAL;
    of_node_put(np);
    if (rc || res.start != MC_PL_BASE || resource_size(&res) < 2 * MC_MIB ||
        resource_size(&res) > MC_MAX_MIB * MC_MIB || sbi_probe_extension(MC_SBI_SYNC) <= 0)
        return -ENODEV;
    ram = arch_memremap_wb(res.start, resource_size(&res));
    if (!ram)
        return -ENOMEM;
    memcpy(&info, ram + MC_INFO, sizeof(info));
    if (info.magic != MC_MAGIC || info.bytes != resource_size(&res) ||
        info.key_len > PAGE_SIZE || !is_valid_ether_addr(info.mac)) {
        pr_err("morecore: missing or incompatible PS service\n");
        iounmap((__force void __iomem *)ram);
        return -ENODEV;
    }
    {
        struct sbiret caps = sbi_ecall(MC_SBI_SYNC, 3, 0, 0, 0, 0, 0, 0);

        info.features &= ~MC_F_DOT16;
        if (!caps.error && (caps.value & 1))
            info.features |= MC_F_DOT16;
    }
    if (info.features & MC_F_RNG) {
        /* Seed supplied by the trusted boot controller using getrandom. */
        add_hwgenerator_randomness(ram + MC_SEED, 32, 256, false);
        memzero_explicit(ram + MC_SEED, MC_LINE);
        mc_sync(MC_SEED, MC_LINE);
    }
    /* mcclock chooses the source once the local RTC has been probed. */
    rc = misc_register(&mc_dev);
    if (rc)
        pr_err("morecore: mcshm init failed: %d\n", rc);
    if (info.sectors) {
        rc = mc_disk_init();
        if (rc)
            pr_err("morecore: disk init failed: %d\n", rc);
    }
    if (info.features & MC_F_NET) {
        rc = mc_net_init();
        if (rc)
            pr_err("morecore: network init failed: %d\n", rc);
    }
    pr_info("morecore: %u MiB HP0, %u sectors, flags %#x\n",
            info.bytes / MC_MIB, info.sectors, info.features);
    return 0;
}
late_initcall(mc_init);
MODULE_DESCRIPTION("MoreCore HP0 shared memory, block and network devices");
MODULE_LICENSE("GPL");
