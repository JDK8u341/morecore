// SPDX-License-Identifier: GPL-2.0
// ARM backend for the PL block device, private TAP, LAN and compute jobs.
// The disk is one locked regular file. Guest-provided offsets never name
// host files or physical addresses.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <arpa/inet.h>
#include <linux/if_tun.h>
#include <linux/virtio_net.h>
#include <linux/if_packet.h>
#include <linux/if_ether.h>
#include <pthread.h>
#include <semaphore.h>
#include <signal.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/random.h>
#include <sys/stat.h>
#include <sys/timex.h>
#include <sys/uio.h>
#include <poll.h>
#include <time.h>
#include <unistd.h>
#ifdef __ARM_NEON
#include <arm_neon.h>
#endif
#include "mc_platform.h"
#include "mcgro.h"

static _Atomic sig_atomic_t stopping;
static uint8_t *ram;
static uint32_t bytes, sectors;
static int image, tap, lan = -1;
static int tap_vnet, lan_vnet, lan_gro;
static unsigned long long joined;
static unsigned long long segmented, partial;
static int event_fd = -1;
static int fabric = -1;
static unsigned disk_grace, job_grace;
static uint32_t normal_mib = MC_RAM_MAX_MIB;
static uint8_t mac[6];
static uint64_t reads, writes, flushes, jobs, tx, rx, drops, aggregated;
_Static_assert(MC_TX_DATA + (MC_SLOTS - 1) * MC_SLOT +
               sizeof(struct mc_frame) <= MC_DISK_DATA, "TX guard space");
_Static_assert(offsetof(struct mc_frame, data) == MC_TX_HEADER, "TX header");
_Static_assert(offsetof(struct mc_rx_frame, data) == MC_RX_HEADER, "RX header");
_Static_assert(sizeof(struct mc_response) <= MC_LINE, "device reply must fit one line");
_Static_assert(MC_RX_DATA + (MC_SLOTS - 1) * MC_RX_STRIDE +
               sizeof(struct mc_rx_frame) <= MC_RESERVED, "RX guard space");

static void fail(const char *what)
{
    perror(what);
    exit(EXIT_FAILURE);
}

static void stop(int sig)
{
    (void)sig;
    stopping = 1;
}

/* The PS device tree already owns the interrupt line. Leave the original
 * driver in place, handle the source with mcps and use UIO only for the
 * GIC event. Shared sequence numbers remain authoritative. */
static int rearm(void)
{
    uint32_t one = 1;
    if (ioctl(event_fd, MC_ARM_IRQ, &one))
        return -1;
    return write(fabric, &one, sizeof(one)) == sizeof(one) ? 0 : -1;
}

static void mask_source(void)
{
    uint32_t zero = 0, one = 1;
    if (fabric < 0)
        return;
    if (!ioctl(event_fd, MC_ARM_IRQ, &zero) &&
        write(fabric, &one, sizeof(one)) != sizeof(one))
        perror("restore UIO");
    close(fabric);
    fabric = -1;
}

static void open_fabric(const char *path)
{
    uint32_t caps;
    if (!path || !strcmp(path, "-") || event_fd < 0 ||
        ioctl(event_fd, MC_CAPS, &caps) || !(caps & MC_CAP_FABRIC))
        return;
    fabric = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW);
    if (fabric < 0 || flock(fabric, LOCK_EX | LOCK_NB)) {
        perror("fabric IRQ unavailable, using polling");
        if (fabric >= 0) close(fabric);
        fabric = -1;
    } else if (rearm()) {
        perror("fabric IRQ init, using polling");
        mask_source();
    }
}

static void service_fabric(void)
{
    uint32_t count;
    if (fabric < 0)
        return;
    ssize_t n = read(fabric, &count, sizeof(count));
    if (n < 0 && (errno == EAGAIN || errno == EINTR))
        return;
    /* Clear the level before rechecking all counters, including requests
     * that arrived while the interrupt controller was masked. */
    if (n == sizeof(count) && !rearm())
        return;
    fprintf(stderr, "fabric notification failed, reverting to polling\n");
    mask_source();
}

static inline void barrier(void)
{
#if defined(__arm__) || defined(__aarch64__)
    __asm__ volatile("dmb sy" ::: "memory");
#else
    __sync_synchronize();
#endif
}

static uint32_t observe(unsigned offset)
{
    uint32_t v = *(volatile uint32_t *)(ram + offset);
    barrier();
    return v;
}

static void publish(unsigned offset, uint32_t v)
{
    barrier();
    *(volatile uint32_t *)(ram + offset) = v;
    barrier();
}

static void backoff(unsigned *idle)
{
    if (*idle < 50) {
        ++*idle;
        usleep(50);
    } else {
        usleep(600);
    }
}

static int service_io(struct mc_request r)
{
    uint64_t pos = (uint64_t)r.offset * 512;
    uint32_t done = 0;
    if (r.op == MC_FLUSH) {
        if (r.offset || r.len)
            return EINVAL;
        flushes++;
        return fdatasync(image) ? errno : 0;
    }
    if ((r.op != MC_READ && r.op != MC_WRITE && r.op != MC_FUA) ||
        !r.len || r.len > MC_DISK_LIMIT || (r.len & 511) ||
        pos + r.len > (uint64_t)sectors * 512)
        return EINVAL;
    while (done < r.len) {
        uint8_t *p = ram + MC_DISK_DATA + done;
        ssize_t n = r.op == MC_READ ? pread(image, p, r.len - done, pos + done)
                                    : pwrite(image, p, r.len - done, pos + done);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0)
            return n < 0 ? errno : EIO;
        done += n;
    }
    if (r.op == MC_READ)
        reads += done;
    else
        writes += done;
    if (r.op == MC_FUA) {
        flushes++;
        if (fdatasync(image))
            return errno;
    }
    return 0;
}

static int service_job(struct mc_request r, uint32_t *result)
{
    if (r.offset < MC_RESERVED || r.offset >= bytes || (r.offset & 4095) ||
        !r.len || (r.len & 3) || r.len > bytes - r.offset ||
        (r.op != MC_SUM && r.op != MC_INVERT && r.op != MC_ZERO))
        return EINVAL;
    uint32_t *p = (uint32_t *)(ram + r.offset);
    if (r.op == MC_ZERO) {
        memset(p, 0, r.len);
        return 0;
    }
    uint32_t sum = 0;
    size_t i = 0;
#ifdef __ARM_NEON
    /* Separate reads from writes on the PS write-combining mapping.
     * Two complete lines fit in A9 NEON registers without spilling. */
    if (r.op == MC_INVERT) {
        uint32x4_t acc = vdupq_n_u32(0);
        for (; i + 32 <= r.len / 4; i += 32) {
            uint32x4_t x[8];
            for (int j = 0; j < 8; ++j)
                x[j] = vld1q_u32(p + i + 4*j);
            __asm__ volatile("" ::: "memory");
            for (int j = 0; j < 8; ++j) {
                acc = vaddq_u32(acc, x[j]);
                vst1q_u32(p + i + 4*j, vmvnq_u32(x[j]));
            }
        }
        uint32_t parts[4];
        vst1q_u32(parts, acc);
        sum = parts[0] + parts[1] + parts[2] + parts[3];
    }
#endif
    for (; i < r.len / 4; ++i) {
        uint32_t x = p[i];
        sum += x;
        if (r.op == MC_INVERT)
            p[i] = ~x;
    }
    jobs++;
    *result = sum;
    return 0;
}

/* The network loop waits for the fabric IRQ (or a timeout) when idle.
 * Disk and compute workers drain their respective sequences independently. */
struct channel {
    unsigned slot;
    sem_t wake;
    atomic_int parked;
    atomic_uint last;
};
static struct channel storage = { .slot=MC_DISK_REQ }, jobs_in = { .slot=MC_JOB_REQ };

static int claim(struct channel *ch)
{
    return atomic_load_explicit(&ch->parked, memory_order_acquire) &&
           observe(ch->slot) != atomic_load_explicit(&ch->last, memory_order_relaxed) &&
           atomic_exchange_explicit(&ch->parked, 0, memory_order_acq_rel);
}

static void notify(struct channel *ch)
{
    if (claim(ch))
        sem_post(&ch->wake);
}

static void complete(unsigned slot, uint32_t seq, struct mc_request r)
{
    struct mc_response *reply = (void *)(ram + slot + MC_LINE);
    uint32_t result = 0;
    int err;
    if (slot == MC_JOB_REQ && r.op == MC_WALL) {
        /* No addresses or payloads. Sample on demand, after loading PL
         * Linux, so file transfer and boot time cannot skew the clock. */
        struct timex tx = {0};
        struct timespec stamp;
        int state = adjtimex(&tx);
        err = 0;
        if (r.offset || r.len)
            err = EINVAL;
        else if (clock_gettime(CLOCK_REALTIME, &stamp))
            err = errno;
        else if (stamp.tv_sec < 0 || (uint64_t)stamp.tv_sec > UINT32_MAX)
            err = ERANGE;
        else {
            result = stamp.tv_sec;
            reply->nsec = stamp.tv_nsec;
            reply->clock_flags = MC_WALL_LIVE |
                (state >= 0 && state < TIME_ERROR && !(tx.status & STA_UNSYNC) ? MC_WALL_SYNC : 0);
        }
    } else {
        err = slot == MC_DISK_REQ ? service_io(r) : service_job(r, &result);
    }
    if (err)
        fprintf(stderr, "request op=%u pos=%u size=%u failed: %s\n",
                r.op, r.offset, r.len, strerror(err));
    reply->error = err;
    reply->result = result;
    publish(slot + MC_LINE, seq);
}

/* When IRQ-driven, the main loop is already awake. While the worker is
 * parked we can answer one small request without a second scheduler hop.
 * Leave all disk traffic and long jobs to their dedicated threads. */
static void dispatch_jobs(void)
{
    struct channel *ch = &jobs_in;
    if (!claim(ch))
        return;
    if (fabric >= 0) {
        /* Re-read after claiming: the worker can have unparked and
         * parked again since our first check. */
        uint32_t seq = observe(ch->slot);
        if (seq != ch->last) {
            struct mc_request r;
            memcpy(&r, ram + MC_JOB_DESC, sizeof(r));
            if (r.len <= 4096 && (r.op == MC_SUM || r.op == MC_INVERT || r.op == MC_WALL)) {
                complete(ch->slot, seq, r);
                ch->last = seq;
                atomic_store_explicit(&ch->parked, 1, memory_order_release);
                return;
            }
        }
    }
    sem_post(&ch->wake);
}

static void *worker(void *arg)
{
    struct channel *ch = arg;
    int disk = ch->slot == MC_DISK_REQ;
    unsigned slot = ch->slot;
    unsigned desc = disk ? MC_DISK_DESC : MC_JOB_DESC;
    uint32_t last = observe(slot + MC_LINE);
    unsigned idle = 0;
    unsigned grace = disk ? disk_grace : job_grace;
    while (!stopping) {
        uint32_t seq = observe(slot);
        if (seq == last) {
            if (idle < 50 && idle < grace) {
                ++idle;
                usleep(20);
            } else if (idle < grace) {
                /* Without fabric interrupts, cover short gaps between
                 * bursts before switching back to the common timer. */
                ++idle;
                usleep(175);
            } else {
                ch->last = last;
                atomic_store_explicit(&ch->parked, 1, memory_order_seq_cst);
                /* Close the race with an IRQ just before parking. */
                notify(ch);
                while (sem_wait(&ch->wake))
                    if (errno != EINTR) fail("worker wait");
                last = ch->last;
            }
            continue;
        }
        idle = 0;
        struct mc_request r;
        memcpy(&r, ram + desc, sizeof(r));
        complete(slot, seq, r);
        last = seq;
    }
    return NULL;
}

static int open_tap(void)
{
    struct ifreq ifr = { .ifr_name = "mcps0", .ifr_flags = IFF_TAP | IFF_NO_PI };
    int fd = open("/dev/net/tun", O_RDWR | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0)
        fail("mcps0 TAP");
    const char *mode = getenv("MC_NET_OFFLOAD");
    lan_gro = !mode || !strcmp(mode, "auto");
    lan_vnet = lan_gro || !strcmp(mode, "vnet");
    if (!mode || strcmp(mode, "off")) {
        unsigned features = 0;
        if (!ioctl(fd, TUNGETFEATURES, &features) && (features & IFF_VNET_HDR))
            ifr.ifr_flags |= IFF_VNET_HDR;
    }
    if (ioctl(fd, TUNSETIFF, &ifr) < 0)
        fail("mcps0 TAP");
    if (ifr.ifr_flags & IFF_VNET_HDR) {
        int size = sizeof(struct virtio_net_hdr);
        if (ioctl(fd, TUNSETVNETHDRSZ, &size))
            fail("mcps0 VNET header size");
        tap_vnet = 1;
        if (ioctl(fd, TUNSETOFFLOAD, TUN_F_CSUM | TUN_F_TSO4 | TUN_F_TSO6 | TUN_F_TSO_ECN) &&
            ioctl(fd, TUNSETOFFLOAD, TUN_F_CSUM))
            fprintf(stderr, "No TAP receive offloads available\n");
    }
    int ctl = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    ifr.ifr_mtu = MC_PRIVATE_MTU;
    if (ctl < 0 || ioctl(ctl, SIOCSIFMTU, &ifr))
        fail("mcps0 MTU");
    close(ctl);
    return fd;
}

/* One dedicated guest MAC. Never bind to the physical management NIC. */
static int open_lan(void)
{
    struct ifreq ifr = { .ifr_name = "mclan0" };
    int fd = socket(AF_PACKET, SOCK_RAW | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    int one = 1;
    struct sockaddr_ll addr = { .sll_family = AF_PACKET, .sll_protocol = htons(ETH_P_ALL) };
    if (fd < 0 || ioctl(fd, SIOCGIFINDEX, &ifr) < 0)
        fail("mclan0 index");
    addr.sll_ifindex = ifr.ifr_ifindex;
    if (ioctl(fd, SIOCGIFHWADDR, &ifr) < 0)
        fail("mclan0 MAC");
    memcpy(mac, ifr.ifr_hwaddr.sa_data, ETH_ALEN);
    if (setsockopt(fd, SOL_PACKET, PACKET_IGNORE_OUTGOING, &one, sizeof(one)) ||
        setsockopt(fd, SOL_PACKET, PACKET_VNET_HDR, &one, sizeof(one)) ||
        bind(fd, (struct sockaddr *)&addr, sizeof(addr)))
        fail("mclan0 bind");
    /* PL joins both groups on its own NIC. Request these exact groups
     * on the PS macvlan too, without accepting unrelated unicast. */
    for (int group = 251; group <= 252; ++group) {
        struct packet_mreq m = { .mr_ifindex = addr.sll_ifindex,
            .mr_type = PACKET_MR_MULTICAST, .mr_alen = ETH_ALEN,
            .mr_address = { 1,0,0x5e,0,0,group } };
        if (setsockopt(fd, SOL_PACKET, PACKET_ADD_MEMBERSHIP, &m, sizeof(m)))
            fail("mclan0 multicast");
    }
    return fd;
}

/* Snapshot the little-endian metadata separately from the payload.
 * A requested checksum must never alter an Ethernet address. Only
 * TCP segmentation can exceed the selected port's wire MTU. */
static int valid_tx(const struct virtio_net_hdr *v, unsigned n, unsigned mtu)
{
    unsigned type = v->gso_type & ~VIRTIO_NET_HDR_GSO_ECN;
    if (v->hdr_len > n || (v->flags & ~VIRTIO_NET_HDR_F_NEEDS_CSUM))
        return 0;
    if ((v->flags & VIRTIO_NET_HDR_F_NEEDS_CSUM) &&
        (v->csum_start < ETH_HLEN || (unsigned)v->csum_start + v->csum_offset + 2 > n))
        return 0;
    if (v->gso_type == VIRTIO_NET_HDR_GSO_NONE)
        return n <= mtu + ETH_HLEN + 4;
    return (type == VIRTIO_NET_HDR_GSO_TCPV4 || type == VIRTIO_NET_HDR_GSO_TCPV6) &&
           v->flags == VIRTIO_NET_HDR_F_NEEDS_CSUM && v->hdr_len >= ETH_HLEN &&
           v->gso_size > 0 && v->gso_size <= mtu;
}

static ssize_t transmit(uint16_t port, uint8_t *data, size_t n, struct virtio_net_hdr *v)
{
    if (!port && !tap_vnet)
        return write(tap, data, n);
    struct iovec iov[] = {{v, sizeof(*v)}, {data, n}};
    ssize_t sent = writev(port ? lan : tap, iov, 2);
    return sent < 0 ? sent : sent - (ssize_t)sizeof(*v);
}

static int consume_tx(uint32_t *tail)
{
    uint32_t head = observe(MC_NET_TX);
    if (head == *tail)
        return 0;
    if (head - *tail > MC_SLOTS)
        return -1;
    while (*tail != head) {
        struct mc_frame *f = (void *)(ram + MC_TX_DATA + (*tail % MC_SLOTS) * MC_SLOT);
        unsigned n = f->len, port = f->port;
        struct virtio_net_hdr v = {0};
        _Static_assert(sizeof(v)==sizeof(f->vnet), "VNET header size");
        if (port ? lan_vnet : tap_vnet)
            memcpy(&v, f->vnet, sizeof(v));
        _Alignas(4) uint8_t copy[MC_TX_GSO + 2];
        uint8_t *packet = copy + 2;
        if (n > MC_TX_GSO || MC_TX_SPAN(n) > head - *tail)
            return -1;
        if (n < ETH_HLEN || port > 1 || (port && lan < 0) ||
            !valid_tx(&v, n, port ? ETH_DATA_LEN : MC_PRIVATE_MTU)) {
            drops++;
        } else {
            // Snapshot and validate before crossing the LAN trust boundary.
            memcpy(packet, f->data, n);
            if (port && memcmp(packet + ETH_ALEN, mac, ETH_ALEN))
                drops++;
            else if (transmit(port, packet, n, &v) != (ssize_t)n)
                drops++;
            else {
                tx++;
                segmented += !!v.gso_type;
                partial += !!(v.flags & VIRTIO_NET_HDR_F_NEEDS_CSUM);
            }
        }
        *tail += MC_TX_SPAN(n);
    }
    publish(MC_NET_TX_ACK, *tail);
    return 1;
}

static int produce_rx(uint32_t *head, int fd, uint16_t port)
{
    /* The network thread is the sole producer. Keep scratch frames
     * out of the small shared pool and off the service thread stack. */
    static struct mc_lan_batch group;
    static struct mc_rx_frame local;
    int combine = port && lan_gro;
    unsigned count = 0;
    uint32_t ack = observe(MC_NET_RX_ACK);
    if (*head - ack > MC_SLOTS)
        return -1;
    for (unsigned i=0; i<16 && *head - ack <= MC_SLOTS - MC_SPAN(MC_RX_LIMIT); ++i) {
        struct mc_rx_frame *dst = (void *)(ram + MC_RX_DATA +
                                           (*head % MC_SLOTS) * MC_RX_STRIDE);
        struct mc_rx_frame *f = combine ? &local : dst;
        struct iovec iov[] = {{f->vnet, sizeof(f->vnet)}, {f->data, sizeof(f->data)}};
        ssize_t n = (port || tap_vnet) ? readv(fd, iov, 2) : read(fd, f->data, MC_TX_LIMIT + 1);
        if (n < 0 && (errno == EAGAIN || errno == EINTR || errno == ENETDOWN))
            break;
        if (n <= 0)
            return -1;
        if (port || tap_vnet)
            n -= (ssize_t)sizeof(f->vnet);
        else
            memset(f->vnet, 0, sizeof(f->vnet));
        if (n < ETH_HLEN || (n > (ssize_t)(port ? ETH_FRAME_LEN+4 : MC_TX_LIMIT) && !f->vnet[1])) {
            drops++;
            continue;
        }
        f->len = n;
        f->port = port;
        if (n > (ssize_t)(port ? ETH_FRAME_LEN+4 : MC_TX_LIMIT))
            ++aggregated;
        rx++;
        if (combine && lan_receive(&group, dst, f, mac)) {
            ++joined;
            continue;
        }
        *head += MC_SPAN(n);
        count++;
    }
    if (combine) lan_flush(&group);
    if (count)
        publish(MC_NET_RX, *head);
    return count;
}

static int network(void)
{
    uint32_t head = observe(MC_NET_RX), tail = observe(MC_NET_TX_ACK);
    unsigned idle = 0;
    struct pollfd fds[3] = {{tap, POLLIN, 0}, {lan, POLLIN, 0}, {-1, POLLIN, 0}};
    const struct timespec period = { .tv_nsec=1000000 };
    const struct timespec watchdog = { .tv_nsec=20000000 };
    int polled = 0;
    while (!stopping) {
        service_fabric();
        notify(&storage);
        dispatch_jobs();
        int a = consume_tx(&tail);
        uint32_t online = observe(MC_NET_UP);
        fds[0].fd = (online & 1U) ? tap : -1;
        fds[1].fd = (online & 2U) ? lan : -1;
        int b = fds[0].fd >= 0 && (!polled || fds[0].revents) ? produce_rx(&head, tap, 0) : 0;
        int c = fds[1].fd >= 0 && (!polled || fds[1].revents) ? produce_rx(&head, lan, 1) : 0;
        polled = 0;
        if (a < 0 || b < 0 || c < 0) {
            fprintf(stderr, "network backend failed, storage remains active\n");
            return 1;
        }
        if ((b || c) && event_fd >= 0 && ioctl(event_fd, MC_KICK))
            perror("RX notification");
        if (a || b || c)
            idle = 0;
        else if ((idle >= 50 || fabric >= 0) &&
                 head - observe(MC_NET_RX_ACK) <= MC_SLOTS - MC_SPAN(MC_RX_LIMIT)) {
            fds[2].fd = fabric;
            polled = ppoll(fds, 3, fabric >= 0 ? &watchdog : &period, NULL) >= 0;
        } else
            backoff(&idle);
    }
    return 0;
}

static int locked_file(const char *path, off_t *size)
{
    struct stat st;
    int fd = open(path, O_RDWR | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0 || flock(fd, LOCK_EX | LOCK_NB) || fstat(fd, &st))
        fail(path);
    if (!S_ISREG(st.st_mode) || st.st_nlink != 1 || (st.st_size & 4095) ||
        st.st_size < 8 * MC_MIB || st.st_size / 512 > UINT32_MAX) {
        fprintf(stderr, "expected a dedicated, page-aligned disk image\n");
        exit(2);
    }
    *size = st.st_size;
    return fd;
}

static void prepare(const char *path)
{
    struct stat st;
    time_t now = time(NULL);
    struct mc_info h = { .bytes = bytes, .sectors = sectors,
                         .time_sec = now > 0 && (uint64_t)now <= UINT32_MAX ? now : 0,
                         .features = MC_F_NET | MC_F_RNG | MC_F_CLOCK };
    const char *medium = getenv("MC_DISK_KIND");
    if (medium && !strcmp(medium, "SD")) h.features |= MC_F_SD;
    if (medium && !strcmp(medium, "eMMC")) h.features |= MC_F_EMMC;
    if (event_fd >= 0)
        h.features |= MC_F_IRQ;
    h.ram_mib = normal_mib;
    int key = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (key < 0 || fstat(key, &st))
        fail(path);
    if (!S_ISREG(st.st_mode) || !st.st_size || st.st_size > 4096) {
        fprintf(stderr, "expected a public key file up to 4096 bytes\n");
        exit(2);
    }
    if (observe(MC_INFO)) {
        fprintf(stderr, "window already initialized, refusing to reset live state\n");
        exit(2);
    }
    if (read(key, ram + MC_KEY, st.st_size) != st.st_size)
        fail("public key");
    close(key);
    if (memcmp(ram + MC_KEY, "ssh-ed25519 ", 12) || memchr(ram + MC_KEY, 0, st.st_size)) {
        fprintf(stderr, "expected an OpenSSH Ed25519 public key\n");
        exit(2);
    }
    h.key_len = st.st_size;
    if (getrandom(ram + MC_SEED, 32, 0) != 32)
        fail("getrandom");
    if (tap_vnet)
        h.features |= MC_F_TAP_VNET;
    if (lan >= 0)
        h.features |= MC_F_LAN | (lan_vnet ? MC_F_LAN_VNET : 0);
    memcpy(h.mac, mac, sizeof(mac));
    memcpy(ram + MC_INFO, &h, sizeof(h));
    publish(MC_INFO, MC_MAGIC);
}

int main(int argc, char **argv)
{
    pthread_t io_thread, job_thread;
    off_t size;
    if ((argc != 4 && argc != 5) || (strcmp(argv[3], "lan") && strcmp(argv[3], "private"))) {
        fprintf(stderr, "usage: mcservice DISK.img AUTHORIZED_KEYS lan|private [FABRIC_UIO|-]\n");
        return 2;
    }
    image = locked_file(argv[1], &size);
    sectors = size / 512;
    off_t offset = 0;
#ifdef MC_QEMU_TEST
    int fd = open("virt.ram", O_RDWR | O_CLOEXEC);
    bytes = 16 * MC_MIB;
    offset = MC_PL_BASE - 0x80000000U;
    if (fd < 0)
        fail("QEMU RAM");
#else
    int fd = open("/dev/mcps", O_RDWR | O_CLOEXEC);
    if (fd < 0 || flock(fd, LOCK_EX | LOCK_NB) || ioctl(fd, MC_SIZE, &bytes))
        fail("mcps ownership");
    if (ioctl(fd, MC_RAM_MIB, &normal_mib))
        fail("normal memory size");
    if (!ioctl(fd, MC_KICK))
        event_fd = fd;
    else if (errno != EOPNOTSUPP)
        fail("event capability");
#endif
    if (bytes < 2 * MC_MIB || bytes > MC_MAX_MIB * MC_MIB)
        return 2;
    ram = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, offset);
    if (ram == MAP_FAILED)
        fail("mcps mapping");
    tap = open_tap();
    memcpy(mac, "\x02\x4d\x43\x00\x00\x01", 6);
    if (!strcmp(argv[3], "lan"))
        lan = open_lan();
    signal(SIGINT, stop);
    signal(SIGTERM, stop);
    prepare(argv[2]);
    open_fabric(argc == 5 ? argv[4] : NULL);
    disk_grace = fabric < 0 ? 200 : 6;
    job_grace = fabric < 0 ? 200 : 0;
    if (sem_init(&storage.wake, 0, 0) || sem_init(&jobs_in.wake, 0, 0))
        fail("worker semaphore");
    int rc = pthread_create(&io_thread, NULL, worker, &storage);
    if (!rc)
        rc = pthread_create(&job_thread, NULL, worker, &jobs_in);
    if (rc) {
        errno = rc;
        fail("worker");
    }
    printf("Ready: HP0=%u MiB disk=%u MiB LAN=%d fabric_irq=%d\n", bytes / MC_MIB,
           sectors / 2048, lan >= 0, fabric >= 0);
    fflush(stdout);
    rc = network();
    printf("VNET TX segmented=%llu partial=%llu\n", segmented, partial);
    mask_source();
    while (!stopping) {
        /* A failed network must not stall disk or shared-buffer jobs. */
        notify(&storage);
        notify(&jobs_in);
        usleep(600);
    }
    sem_post(&storage.wake);
    sem_post(&jobs_in.wake);
    pthread_join(io_thread, NULL);
    pthread_join(job_thread, NULL);
    sem_destroy(&storage.wake);
    sem_destroy(&jobs_in.wake);
    if (fdatasync(image))
        fail("disk sync");
    printf("disk read=%llu written=%llu flush=%llu jobs=%llu TX=%llu RX=%llu drops=%llu GRO=%llu joined=%llu\n",
           (unsigned long long)reads, (unsigned long long)writes, (unsigned long long)flushes,
           (unsigned long long)jobs, (unsigned long long)tx, (unsigned long long)rx,
           (unsigned long long)drops, (unsigned long long)aggregated, joined);
    munmap(ram, bytes);
    close(fd);
    close(image);
    return rc;
}
