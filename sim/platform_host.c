// SPDX-License-Identifier: GPL-2.0
// Exercise the real ARM backend with temporary storage and packet sockets.
// No overlay, privileges or network device required.
#define main mcservice_main
#include "../board/platform/mcservice.c"
#undef main
#include <assert.h>
#ifdef NDEBUG
#error "These tests require assertions"
#endif

static void test_notifications(struct channel *ch)
{
    assert(!sem_init(&ch->wake, 0, 0));
    ch->last = UINT32_MAX;
    publish(ch->slot, ch->last);
    atomic_store(&ch->parked, 1);
    notify(ch);
    assert(sem_trywait(&ch->wake) && errno == EAGAIN);
    /* At wrap, including a wake arriving before the worker blocks. */
    publish(ch->slot, 0);
    notify(ch);
    notify(ch);
    assert(!sem_trywait(&ch->wake));
    assert(sem_trywait(&ch->wake) && errno == EAGAIN);
    /* Counters can advance many times while the worker is active. */
    ch->last = 40;
    publish(ch->slot, 41);
    notify(ch);
    assert(sem_trywait(&ch->wake) && errno == EAGAIN);
    atomic_store(&ch->parked, 1);
    notify(ch);
    assert(!sem_trywait(&ch->wake));
    assert(!sem_destroy(&ch->wake));
}

/* Interleave short inline replies, large requests on the real worker,
 * sequence wrap and a switch back to polling without repeating an op. */
static void test_dispatch(void)
{
    struct channel *ch = &jobs_in;
    struct mc_request *req = (void *)(ram + MC_JOB_DESC);
    struct mc_response *ack = (void *)(ram + MC_JOB_REQ + MC_LINE);
    uint32_t *data = (void *)(ram + MC_RESERVED);
    const uint32_t initial = UINT32_MAX - 15;
    pthread_t th;
    assert(!sem_init(&ch->wake, 0, 0));
    ch->parked = 0;
    fabric = 7; /* capability only, no UIO syscalls in dispatch_jobs() */
    job_grace = 0;
    publish(ch->slot, initial);
    publish(ch->slot + MC_LINE, initial);
    assert(!pthread_create(&th, NULL, worker, ch));
    while (!ch->parked) sched_yield();
    uint64_t before = jobs;
    for (unsigned i = 1; i <= 1000; i++) {
        uint32_t seq = initial + i;
        uint32_t n = (i % 5 < 4 ? 4096 : 8192) / 4;
        uint32_t sum = 0;
        if (i == 900) fabric = -1;
        for (unsigned j = 0; j < n; j++) sum += data[j] = j ^ i;
        *req = (struct mc_request){ MC_INVERT, MC_RESERVED, n * 4 };
        publish(ch->slot, seq);
        dispatch_jobs();
        if (i == 1)
            assert(ch->parked && ch->last == seq && observe(ch->slot + MC_LINE) == seq);
        for (unsigned j = 0; observe(ch->slot + MC_LINE) != seq; ++j) {
            assert(j < 1000000);
            dispatch_jobs();
            sched_yield();
        }
        assert(!ack->error && ack->result == sum);
        for (unsigned j = 0; j < n; j++) assert(data[j] == ~(j ^ i));
    }
    stopping = 1;
    sem_post(&ch->wake);
    assert(!pthread_join(th, NULL));
    assert(jobs == before + 1000);
    stopping = 0;
    assert(!sem_destroy(&ch->wake));
}

static void test_clock(void)
{
    const struct mc_response *ack = (void *)(ram + MC_JOB_ACK);
    struct mc_request r = { .op = MC_WALL };
    time_t before = time(NULL);
    complete(MC_JOB_REQ, 73, r);
    assert(observe(MC_JOB_ACK) == 73 && !ack->error);
    assert(ack->result >= before && ack->result <= time(NULL));
    assert(ack->nsec < 1000000000 && (ack->clock_flags & MC_WALL_LIVE));
    r.offset = MC_RESERVED;
    complete(MC_JOB_REQ, 74, r);
    assert(observe(MC_JOB_ACK) == 74 && ack->error == EINVAL);
    puts("PS clock PASS: on demand, nanoseconds and no guest addresses");
}

static void test_disk(void)
{
    struct mc_request r = { MC_FUA, sectors - MC_DISK_LIMIT / 512, MC_DISK_LIMIT };
    uint8_t *p = ram + MC_DISK_DATA;
    for (unsigned i = 0; i < r.len; i++)
        p[i] = i ^ (i >> 8);
    assert(!service_io(r));
    memset(p, 0, r.len);
    r.op = MC_READ;
    assert(!service_io(r));
    for (unsigned i = 0; i < r.len; i++)
        assert(p[i] == (uint8_t)(i ^ (i >> 8)));
    r.offset++;
    assert(service_io(r) == EINVAL);
    r.offset = UINT32_MAX;
    assert(service_io(r) == EINVAL);
    r.offset = 0;
    r.len++;
    assert(service_io(r) == EINVAL);
    r.len = 1;
    assert(service_io(r) == EINVAL);
    r.len = 0;
    assert(service_io(r) == EINVAL);
    r.op = MC_FLUSH;
    assert(!service_io(r));
    assert(flushes == 2 && writes == MC_DISK_LIMIT && reads == MC_DISK_LIMIT);
    r.op = MC_INVERT;
    assert(service_io(r) == EINVAL);
}

static void test_job(void)
{
    struct mc_request r = { MC_INVERT, MC_RESERVED, bytes - MC_RESERVED };
    uint32_t result = 0, *p = (void *)(ram + r.offset);
    p[0] = 0x89abcdef;
    assert(!service_job(r, &result));
    assert(result == 0x89abcdef && *p == ~result && p[r.len / 4 - 1] == UINT32_MAX);
    r.op = MC_ZERO;
    assert(!service_job(r, &result));
    assert(!p[0] && !p[r.len / 4 - 1]);
    for (unsigned words=1;words<100;words++) {
        uint32_t expected=0;
        r.len=words*4;
        for (unsigned i=0;i<words;i++) expected+=(p[i]=i*0x651d87adU+words);
        p[words]=0x43524f53;
        r.op=MC_SUM;
        assert(!service_job(r,&result) && result==expected);
        r.op=MC_INVERT;
        assert(!service_job(r,&result) && result==expected);
        assert(p[words]==0x43524f53);
        for (unsigned i=0;i<words;i++) assert(p[i]==~(i*0x651d87adU+words));
    }
    r.offset -= 4096;
    assert(service_job(r, &result) == EINVAL);
    r.offset = MC_RESERVED + 1;
    assert(service_job(r, &result) == EINVAL);
    r.offset = MC_RESERVED;
    r.len = UINT32_MAX - 3;
    assert(service_job(r, &result) == EINVAL);
    r.len = 0;
    assert(service_job(r, &result) == EINVAL);
}

static void test_net(void)
{
    uint32_t index = UINT32_MAX - 9, tail = index, head = index;
    unsigned char packet[1500] = {0}, copy[1500];
    int pair[2];
    assert(MC_TX_SPAN(MC_SLOT-MC_TX_HEADER) == 1);
    assert(MC_TX_SPAN(MC_SLOT-MC_TX_HEADER+1) == 2);
    assert(MC_SPAN(MC_RX_STRIDE-MC_RX_HEADER) == 1);
    assert(MC_SPAN(MC_RX_STRIDE-MC_RX_HEADER+1) == 2);
    assert((MC_RX_HEADER+ETH_HLEN)%4 == 0 && (MC_TX_HEADER+ETH_HLEN)%4 == 0);
    assert(!socketpair(AF_UNIX, SOCK_DGRAM | SOCK_NONBLOCK, 0, pair));
    tap = pair[0];
    for (unsigned i = 0; i < 128; ++i) {
        struct mc_frame *f = (void *)(ram + MC_TX_DATA + (index % MC_SLOTS) * MC_SLOT);
        f->len = sizeof(packet);
        f->port = 0;
        packet[44] = i;
        memcpy(f->data, packet, sizeof(packet));
        publish(MC_NET_TX, index + 1);
        assert(consume_tx(&tail) == 1 && observe(MC_NET_TX_ACK) == index + 1);
        assert(read(pair[1], copy, sizeof(copy)) == sizeof(copy));
        assert(!memcmp(packet, copy, sizeof(copy)));
        publish(MC_NET_RX_ACK, index);
        assert(write(pair[1], packet, sizeof(packet)) == sizeof(packet));
        assert(produce_rx(&head, tap, 0) == 1 && observe(MC_NET_RX) == index + 1);
        struct mc_rx_frame *r = (void *)(ram + MC_RX_DATA + (index % MC_SLOTS) * MC_RX_STRIDE);
        assert(r->port == 0 && r->len == sizeof(packet));
        assert(!memcmp(packet, r->data, sizeof(packet)));
        index++;
    }
    publish(MC_NET_TX, index + MC_SLOTS + 1);
    assert(consume_tx(&tail) < 0);
    /* The real NIC may pass a coalesced TCP packet across both the last
     * ring position and the 32-bit counter wrap. Protect the user pool. */
    head = UINT32_MAX;
    publish(MC_NET_RX_ACK, head);
    unsigned char *large = malloc(MC_RX_LIMIT + 10);
    assert(large);
    /* Private jumbo frame occupies four TX strides across wrap. */
    tail = UINT32_MAX;
    struct mc_frame *end = (void *)(ram + MC_TX_DATA + (MC_SLOTS - 1) * MC_SLOT);
    end->port = 0;
    end->len = MC_TX_LIMIT;
    for (unsigned i=0;i<MC_TX_LIMIT;i++) end->data[i]=i^(i>>6);
    ram[MC_DISK_DATA] = 0xa5;
    publish(MC_NET_TX, tail + 1);
    assert(consume_tx(&tail) < 0);
    publish(MC_NET_TX, tail + MC_TX_SPAN(MC_TX_LIMIT));
    assert(consume_tx(&tail) == 1 && tail == MC_TX_SPAN(MC_TX_LIMIT) - 1);
    assert(read(pair[1], large, MC_TX_LIMIT) == MC_TX_LIMIT);
    assert(!memcmp(end->data, large, MC_TX_LIMIT) && ram[MC_DISK_DATA] == 0xa5);
    assert(write(pair[1], large, MC_TX_LIMIT) == MC_TX_LIMIT);
    assert(produce_rx(&head, tap, 0) == 1 && !head && !aggregated);
    struct mc_rx_frame *back = (void *)(ram + MC_RX_DATA + (MC_SLOTS - 1) * MC_RX_STRIDE);
    assert(!back->port && back->len == MC_TX_LIMIT && !memcmp(back->data, large, MC_TX_LIMIT));
    head = UINT32_MAX;
    publish(MC_NET_RX_ACK, head);
    memset(large, 0, 10);
    for (unsigned i = 0; i < MC_RX_LIMIT; i++) large[10 + i] = i ^ (i >> 6);
    ram[MC_RESERVED] = 0xa5;
    unsigned before = drops;
    assert(write(pair[1], large, MC_RX_LIMIT + 10) == MC_RX_LIMIT + 10);
    assert(!produce_rx(&head, tap, 1) && drops == before + 1 && head == UINT32_MAX);
    large[1] = 1; /* VIRTIO_NET_HDR_GSO_TCPV4 */
    assert(write(pair[1], large, MC_RX_LIMIT + 10) == MC_RX_LIMIT + 10);
    assert(produce_rx(&head, tap, 1) == 1 && head == MC_SPAN(MC_RX_LIMIT) - 1);
    struct mc_rx_frame *last = (void *)(ram + MC_RX_DATA + (MC_SLOTS - 1) * MC_RX_STRIDE);
    assert(observe(MC_NET_RX) == head && last->port == 1 && last->len == MC_RX_LIMIT);
    assert(!memcmp(last->vnet, large, 10) && !memcmp(last->data, large + 10, MC_RX_LIMIT));
    assert(ram[MC_RESERVED] == 0xa5 && aggregated == 1);
    publish(MC_NET_RX_ACK, head - MC_SLOTS);
    assert(!produce_rx(&head, tap, 1));
    publish(MC_NET_RX_ACK, head - MC_SLOTS - 1);
    assert(produce_rx(&head, tap, 1) < 0);
    /* Largest TCP superframe, including wrap in both counters and
     * overlap with the ring's extra physical tail. The service must
     * snapshot the prefix and refuse an invalid checksum destination. */
    struct virtio_net_hdr v = {
        .flags = VIRTIO_NET_HDR_F_NEEDS_CSUM,
        .gso_type = VIRTIO_NET_HDR_GSO_TCPV4,
        .hdr_len = 54, .gso_size = 1460, .csum_start = 34, .csum_offset = 16
    };
    assert(MC_TX_GSO == MC_RX_LIMIT && sizeof(v) == 10);
    assert(valid_tx(&v, 8192, 1500));
    v.gso_size = 0;
    assert(!valid_tx(&v, 8192, 1500));
    v.gso_size = 1460;
    v.csum_offset = UINT16_MAX;
    assert(!valid_tx(&v, 8192, 1500));
    v.csum_offset = 16;
    v.gso_type = VIRTIO_NET_HDR_GSO_TCPV6 | VIRTIO_NET_HDR_GSO_ECN;
    assert(valid_tx(&v, 8192, 1500));
    v.gso_type = VIRTIO_NET_HDR_GSO_TCPV4;
    tap_vnet = 1;
    tail = UINT32_MAX;
    end->len = MC_TX_GSO;
    memcpy(end->vnet, &v, sizeof(v));
    for (unsigned i = 0; i < MC_TX_GSO; ++i)
        end->data[i] = i ^ (i >> 8);
    publish(MC_NET_TX, tail + MC_TX_SPAN(MC_TX_GSO));
    assert(consume_tx(&tail) == 1 && tail == MC_TX_SPAN(MC_TX_GSO)-1);
    assert(read(pair[1], large, MC_TX_GSO+10) == MC_TX_GSO+10);
    assert(!memcmp(&v, large, 10) && !memcmp(end->data, large+10, MC_TX_GSO));
    assert(ram[MC_DISK_DATA] == 0xa5 && segmented == 1 && partial == 1);
    head = UINT32_MAX;
    publish(MC_NET_RX_ACK, head);
    assert(write(pair[1], large, MC_TX_GSO+10) == MC_TX_GSO+10);
    assert(produce_rx(&head, tap, 0) == 1 && head == MC_SPAN(MC_RX_LIMIT)-1);
    assert(last->port == 0 && last->len == MC_RX_LIMIT && !memcmp(last->vnet, large, 10));
    assert(!memcmp(last->data, large+10, MC_RX_LIMIT) && ram[MC_RESERVED] == 0xa5);
    before = drops;
    v.csum_start = 0;
    memcpy(end->vnet, &v, sizeof(v));
    tail = UINT32_MAX;
    assert(consume_tx(&tail) == 1 && drops == before+1);
    assert(read(pair[1], large, MC_TX_GSO+10) < 0 && errno == EAGAIN);
    end->len = UINT32_MAX;
    tail = UINT32_MAX;
    assert(consume_tx(&tail) < 0);
    free(large);
    close(pair[0]);
    close(pair[1]);
}

/* LAN receive checks use local datagrams only. Compare every payload byte
 * and independently fold the merged pseudoheader and packet checksums. */
static uint16_t fold(const unsigned char *p, size_t n, uint32_t v)
{
    for (size_t i = 0; i < n; ++i) {
        v += (i & 1) ? p[i] : 256U*p[i];
        v = (v & 0xffff) + (v >> 16);
    }
    return (uint16_t)~((v & 0xffff) + (v >> 16));
}

static void fix_checksums(uint8_t *p, unsigned n)
{
    put16(p+24, 0);
    put16(p+24, fold(p+14, 20, 0));
    put16(p+50, 0);
    put16(p+50, fold(p+34, n-34, 6+n-34+(uint16_t)~fold(p+26, 8, 0)));
}

static void segment(struct mc_rx_frame *f, unsigned i, unsigned length, int ts)
{
    uint8_t *p = f->data;
    unsigned hdr = ts ? 66 : 54;
    f->len = hdr+length;
    f->port = 1;
    memset(f->vnet, 0, sizeof(f->vnet));
    memset(p, 0, hdr);
    memcpy(p, mac, ETH_ALEN);
    p[6] = 2;
    p[12] = 8;
    p[14] = 0x45;
    put16(p+16, f->len-14);
    put16(p+18, 65534+i);
    p[20] = 64;
    p[22] = 64;
    p[23] = 6;
    p[26] = p[30] = 10;
    p[29] = 7;
    p[33] = 9;
    put16(p+34, 2048);
    put16(p+36, 3000);
    uint32_t seq = UINT32_MAX-1000 + i*1448;
    put16(p+38, seq>>16);
    put16(p+40, seq);
    p[46] = ts ? 0x80 : 0x50;
    p[47] = 0x10;
    p[48] = 64;
    if (ts) {
        p[54] = p[55] = 1;
        p[56] = 8;
        p[57] = 10;
    }
    for (unsigned j = 0; j < length; ++j)
        p[hdr+j] = (uint8_t)(i+9*j);
    fix_checksums(p, f->len);
}

static void test_coalesce(void)
{
    static struct mc_rx_frame a, b, d;
    static struct mc_lan_batch g;
    int pair[2];
    assert(!socketpair(AF_UNIX, SOCK_DGRAM|SOCK_NONBLOCK, 0, pair));
    lan_gro = 1;
    for (int ts = 0; ts <= 1; ++ts) {
        unsigned hdr = ts ? 66 : 54;
        uint32_t head = UINT32_MAX;
        publish(MC_NET_RX_ACK, head);
        for (unsigned i = 0; i < 16; ++i) {
            segment(&a, i, i == 15 ? 57 : 1448, ts);
            if (i == 15) {
                a.data[47] |= 8;
                fix_checksums(a.data, a.len);
            }
            assert(lan_headers(&a, mac) == hdr);
            struct iovec iov[] = {{a.vnet, 10}, {a.data, a.len}};
            assert(writev(pair[1], iov, 2) == 10+a.len);
        }
        assert(produce_rx(&head, pair[0], 1) == 2 && head == 1);
        unsigned used = 0;
        for (int k = 0; k < 2; ++k) {
            struct mc_rx_frame *r = (void *)(ram+MC_RX_DATA+(k ? 0 : MC_SLOTS-1)*MC_RX_STRIDE);
            struct virtio_net_hdr v;
            memcpy(&v, r->vnet, sizeof(v));
            assert(v.flags == VIRTIO_NET_HDR_F_DATA_VALID && v.gso_type == VIRTIO_NET_HDR_GSO_TCPV4);
            assert(v.hdr_len == hdr && v.gso_size == 1448);
            uint8_t *p = r->data;
            assert(net16(p+16) == r->len-14 && p[47] == (k ? 0x18 : 0x10));
            assert(!fold(p+14, 20, 0));
            assert(!fold(p+34, r->len-34, 6+r->len-34+(uint16_t)~fold(p+26, 8, 0)));
            for (unsigned j = hdr; j < r->len; ++j, ++used)
                assert(p[j] == (uint8_t)(used/1448 + 9*(used%1448)));
        }
        assert(used == 15*1448+57 && ram[MC_RESERVED] == 0xa5);
    }
    assert(joined == 28);
    /* Addresses, ACK, ports, options, window, flags, sequence, ID or
     * checksum changes force unaltered delivery to the guest stack. */
    const unsigned changes[] = {0, 6, 12, 14, 15, 18, 20, 22, 23, 26, 30, 34, 37, 38,
                                 41, 43, 46, 47, 48, 53, 56, 60, 24, 50, 100};
    for (unsigned i = 0; i < sizeof(changes)/sizeof(changes[0]); ++i) {
        segment(&a, 0, 1448, 1);
        segment(&b, 1, 1448, 1);
        b.data[changes[i]] ^= 1;
        if (changes[i] != 24 && changes[i] != 50 && changes[i] != 100)
            fix_checksums(b.data, b.len);
        assert(!lan_receive(&g, &d, &a, mac));
        struct mc_rx_frame second;
        assert(!lan_receive(&g, &second, &b, mac));
        lan_flush(&g);
        assert(!memcmp(&a, &d, MC_RX_HEADER+a.len));
        assert(!memcmp(&b, &second, MC_RX_HEADER+b.len));
    }
    lan_gro = 0;
    close(pair[0]);
    close(pair[1]);
}

int main(void)
{
    FILE *file = tmpfile();
    assert(file);
    image = fileno(file);
    bytes = 2 * MC_MIB;
    sectors = 8 * MC_MIB / 512;
    assert(!ftruncate(image, sectors * 512));
    ram = calloc(1, bytes);
    assert(ram);
    test_notifications(&storage);
    test_notifications(&jobs_in);
    test_disk();
    test_job();
    test_dispatch();
    test_clock();
    test_net();
    test_coalesce();
    fclose(file);
    free(ram);
    puts("PS backend PASS: bounds, FUA, flush, IRQ/worker handoff, invert, both rings, GRO, TSO and 32-bit wrap");
    return 0;
}
