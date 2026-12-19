// SPDX-License-Identifier: GPL-2.0
// MoreCore PS memory owner on PYNQ. Load only after verifying the overlay.
// A crashed host service must never leave a live HP0 mapping to freed RAM.
#include <linux/dma-mapping.h>
#include <linux/fs.h>
#include <linux/io.h>
#include <linux/miscdevice.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/platform_device.h>
#include <linux/uaccess.h>
#include <linux/mm.h>
#include <linux/vmalloc.h>
#include <linux/wait.h>
#include "mc_platform.h"

static unsigned int mib = 32;
module_param(mib, uint, 0444);
MODULE_PARM_DESC(mib, "Contiguous PS aperture in MiB (1..64)");
static unsigned int ram_mib;
module_param(ram_mib, uint, 0444);
MODULE_PARM_DESC(ram_mib, "Ordinary PL Linux RAM provided by scattered PS pages (0..512 MiB)");
static unsigned long gp0 = 0x40000000;
module_param(gp0, ulong, 0444);
MODULE_PARM_DESC(gp0, "Board GP0 register base");
static void __iomem *gp;
static struct platform_device *pdev;
static void *pool;
static dma_addr_t bus;
static u32 bytes;
static bool attached;
static DEFINE_MUTEX(lock);
enum { STATUS = 4, ABI = 64, BASE = 68, LENGTH = 72, HP_STATUS = 76,
       PT_BASE = 80, PT_LENGTH = 84, DOORBELL = 88, FEATURES = 92, PS_IRQ = 96 };
static struct file *irq_owner;
static DECLARE_WAIT_QUEUE_HEAD(done_queue);
static unsigned int fabric_events;
module_param(fabric_events, uint, 0444);
MODULE_PARM_DESC(fabric_events, "Fabric interrupt acknowledgements from the PS service");
static bool fabric_enabled;
module_param(fabric_enabled, bool, 0444);
MODULE_PARM_DESC(fabric_enabled, "Interrupt-driven PS backend active");
struct ram_page {
    struct page *page;
    dma_addr_t address;
};
static struct ram_page *pages;
static unsigned int nr_pages;
static __le32 *table;
static dma_addr_t table_bus;
#define TABLE_BYTES (MC_RAM_MAX_MIB * (MC_MIB / 4096) * sizeof(*table))

/* Normal RAM never appears in the user-mappable CMA window. Only the
 * trusted PS kernel writes this table. From DMA mapping to final detach
 * the guest owns each page exclusively, including its PL cache lines. */
static void free_ram(void)
{
    while (nr_pages) {
        struct ram_page *p = &pages[--nr_pages];
        dma_unmap_page(&pdev->dev, p->address, PAGE_SIZE, DMA_BIDIRECTIONAL);
        __free_page(p->page);
        if (!(nr_pages & 255))
            cond_resched();
    }
    kvfree(pages);
    if (table)
        dma_free_wc(&pdev->dev, TABLE_BYTES, table, table_bus);
}

static int allocate_ram(void)
{
    unsigned int count = ram_mib * (MC_MIB / PAGE_SIZE);
    if (!count)
        return 0;
    if (PAGE_SIZE != 4096)
        return -EINVAL;
    pages = kvcalloc(count, sizeof(*pages), GFP_KERNEL);
    table = dma_alloc_wc(&pdev->dev, TABLE_BYTES, &table_bus, GFP_KERNEL);
    if (!pages || !table)
        return -ENOMEM;
    if (!table_bus || !PAGE_ALIGNED(table_bus) || table_bus > 0x40000000U - TABLE_BYTES)
        return -ERANGE;
    memset(table, 0, TABLE_BYTES);
    for (; nr_pages < count; ++nr_pages) {
        struct ram_page *p = &pages[nr_pages];
        if (!(nr_pages & 255))
            cond_resched();
        p->page = alloc_page(GFP_HIGHUSER | __GFP_ZERO | __GFP_RETRY_MAYFAIL |
                             __GFP_NOWARN);
        if (!p->page)
            return -ENOMEM;
        p->address = dma_map_page(&pdev->dev, p->page, 0, PAGE_SIZE, DMA_BIDIRECTIONAL);
        if (dma_mapping_error(&pdev->dev, p->address)) {
            __free_page(p->page);
            return -EIO;
        }
        if (!p->address || !PAGE_ALIGNED(p->address) || p->address >= 0x40000000U) {
            ++nr_pages;
            return -ERANGE;
        }
        table[nr_pages] = cpu_to_le32(p->address | 1U);
    }
    return 0;
}

static bool clear_windows(void)
{
    writel(0, gp + PT_LENGTH);
    writel(0, gp + LENGTH);
    writel(0, gp + PT_BASE);
    writel(0, gp + BASE);
    return !readl(gp + PT_LENGTH) && !readl(gp + LENGTH) &&
           !readl(gp + PT_BASE) && !readl(gp + BASE);
}

static bool idle(void)
{
    return (readl(gp + STATUS) & 31) == 1 && !readl(gp + HP_STATUS);
}

/* uio_pdrv_genirq masks the GIC entry. The backend clears the hardware
 * source here before reenabling that entry. Only its open file may ACK.
 * Release also masks the device if the service terminates unexpectedly. */
static int configure_irq(struct file *file, bool enable)
{
    int rc = 0;

    mutex_lock(&lock);
    if (!attached || !(readl(gp + FEATURES) & MC_CAP_FABRIC)) {
        rc = -EOPNOTSUPP;
    } else if (irq_owner && irq_owner != file) {
        rc = -EBUSY;
    } else {
        writel(enable, gp + PS_IRQ);
        if ((readl(gp + PS_IRQ) & 1) != enable) {
            writel(0, gp + PS_IRQ);
            readl(gp + PS_IRQ);
            enable = false;
            rc = -EIO;
        }
        if (enable && irq_owner)
            ++fabric_events;
        WRITE_ONCE(irq_owner, enable ? file : NULL);
        WRITE_ONCE(fabric_enabled, enable);
        wake_up_interruptible(&done_queue);
    }
    mutex_unlock(&lock);
    return rc;
}

static int mc_release(struct inode *inode, struct file *file)
{
    if (READ_ONCE(irq_owner) == file)
        configure_irq(file, false);
    return 0;
}

static long mc_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
{
    int rc = 0;
    u32 value;

    if (cmd == MC_SIZE)
        return put_user(bytes, (u32 __user *)arg);
    if (cmd == MC_RAM_MIB)
        return put_user(ram_mib, (u32 __user *)arg);
    if (cmd == MC_CAPS)
        return put_user(readl(gp + FEATURES), (u32 __user *)arg);
    if (cmd == MC_ARM_WAIT || cmd == MC_ARM_IRQ) {
        if (!capable(CAP_SYS_RAWIO))
            return -EPERM;
        if (get_user(value, (u32 __user *)arg))
            return -EFAULT;
        if (cmd == MC_ARM_IRQ)
            return value > 1 ? -EINVAL : configure_irq(file, value);
        if (!READ_ONCE(fabric_enabled))
            return -EOPNOTSUPP;
        /* One outstanding command. The shared counter is authoritative
         * even if notifications are coalesced or the service goes away. */
        rc = wait_event_interruptible_timeout(done_queue,
            !READ_ONCE(fabric_enabled) ||
            READ_ONCE(*(u32 *)(pool + MC_WORK_ACK)) == value, msecs_to_jiffies(25));
        return rc < 0 ? rc : 0;
    }
    if (cmd == MC_KICK) {
        if (!capable(CAP_SYS_RAWIO))
            return -EPERM;
        if (!READ_ONCE(attached) || !(readl(gp + FEATURES) & MC_CAP_KICK))
            return -EOPNOTSUPP;
        /* Order writes to the WC mapping before waking the guest. */
        writel(1, gp + DOORBELL);
        return 0;
    }
    if (cmd == MC_BARRIER) {
        mb();
        return 0;
    }
    if (cmd != MC_DETACH)
        return -ENOTTY;
    if (!capable(CAP_SYS_RAWIO))
        return -EPERM;
    mutex_lock(&lock);
    if (attached) {
        if (irq_owner || readl(gp + ABI) != MC_HP_ID || !idle()) {
            rc = -EBUSY;
        } else {
            if (!clear_windows()) {
                rc = -EBUSY;
            } else {
                attached = false;
                module_put(THIS_MODULE);
            }
        }
    }
    mutex_unlock(&lock);
    return rc;
}

static int mc_mmap(struct file *file, struct vm_area_struct *vma)
{
    if (!capable(CAP_SYS_RAWIO))
        return -EPERM;
    if (vma->vm_pgoff || vma->vm_end - vma->vm_start != bytes ||
        !(vma->vm_flags & VM_SHARED) || vma->vm_flags & VM_EXEC)
        return -EINVAL;
    vma->vm_flags &= ~VM_MAYEXEC;
    vma->vm_flags |= VM_DONTDUMP | VM_DONTEXPAND;
    return dma_mmap_wc(&pdev->dev, vma, pool, bus, bytes);
}

static const struct file_operations mc_fops = {
    .owner = THIS_MODULE,
    .release = mc_release,
    .unlocked_ioctl = mc_ioctl,
    .mmap = mc_mmap,
    .llseek = no_llseek,
};
static struct miscdevice mcdev = {
    .minor = MISC_DYNAMIC_MINOR,
    .name = "mcps",
    .fops = &mc_fops,
    .mode = 0600,
};

static int __init mc_init(void)
{
    int rc;
    if (!mib || mib > MC_MAX_MIB || ram_mib > MC_RAM_MAX_MIB || !PAGE_ALIGNED(gp0))
        return -EINVAL;
    bytes = mib * MC_MIB;
    gp = ioremap(gp0, PAGE_SIZE);
    if (!gp)
        return -ENOMEM;
    rc = -ENODEV;
    if (readl(gp + ABI) != MC_HP_ID)
        goto unmap;
    if (ram_mib > MC_RAM_LOW_MIB && !(readl(gp + FEATURES) & MC_CAP_WIDE_RAM)) {
        rc = -EOPNOTSUPP;
        goto unmap;
    }
    rc = -EBUSY;
    if (!idle() || readl(gp + LENGTH) || readl(gp + PT_LENGTH))
        goto unmap;
    pdev = platform_device_register_simple("morecore-hp0", -1, NULL, 0);
    if (IS_ERR(pdev)) {
        rc = PTR_ERR(pdev);
        goto unmap;
    }
    rc = dma_coerce_mask_and_coherent(&pdev->dev, DMA_BIT_MASK(32));
    if (rc)
        goto unregister;
    pool = dma_alloc_wc(&pdev->dev, bytes, &bus, GFP_KERNEL);
    rc = -ENOMEM;
    if (!pool)
        goto unregister;
    rc = -ERANGE;
    if (!bus || !PAGE_ALIGNED(bus) || bus > 0x40000000U - bytes)
        goto free_pool;
    memset(pool, 0, bytes);
    rc = allocate_ram();
    if (rc)
        goto free_pages;
    dma_wmb();
    rc = misc_register(&mcdev);
    if (rc)
        goto free_pages;
    writel(bus, gp + BASE);
    writel(table_bus, gp + PT_BASE);
    if (readl(gp + BASE) != bus || readl(gp + PT_BASE) != table_bus || !idle())
        goto fail;
    writel(mib, gp + LENGTH);
    writel(ram_mib, gp + PT_LENGTH);
    if (readl(gp + LENGTH) != mib || readl(gp + PT_LENGTH) != ram_mib)
        goto fail;
    // Hold a reference independent of all open files until DETACH.
    __module_get(THIS_MODULE);
    attached = true;
    pr_info("mcps: %u MiB shared and %u MiB normal RAM enabled\n", mib, ram_mib);
    return 0;
fail:
    if (!clear_windows()) {
        // Fail closed if the guest raced activation. The owner must
        // remain loaded until the normal stop/detach sequence completes.
        __module_get(THIS_MODULE);
        attached = true;
        pr_err("mcps: unexpected active mapping, stop PL and detach\n");
        return 0;
    }
    misc_deregister(&mcdev);
    rc = -EIO;
free_pages:
    free_ram();
free_pool:
    dma_free_wc(&pdev->dev, bytes, pool, bus);
unregister:
    platform_device_unregister(pdev);
unmap:
    iounmap(gp);
    return rc;
}

static void __exit mc_exit(void)
{
    misc_deregister(&mcdev);
    free_ram();
    dma_free_wc(&pdev->dev, bytes, pool, bus);
    platform_device_unregister(pdev);
    iounmap(gp);
}
module_init(mc_init);
module_exit(mc_exit);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("MoreCore AC880 bounded HP0 DMA window");
