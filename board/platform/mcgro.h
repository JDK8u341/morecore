// SPDX-License-Identifier: GPL-2.0
#ifndef MC_GRO_H
#define MC_GRO_H
/* Optional PS-side receive coalescing for the dedicated LAN. Only join
 * immediately adjacent, already queued TCP data frames. No flow table,
 * no new waits, and at most one 16 KiB ring slot per combined packet.
 * Fall back to the original bytes whenever any property is uncertain.
 * All inspection and checksum calculations use PS-private memory. */
#include <stdint.h>
#include <string.h>
#include <linux/virtio_net.h>
#include <linux/if_ether.h>
#include "mc_platform.h"

enum { MC_IP = ETH_HLEN, MC_TCP = ETH_HLEN + 20, MC_PAYLOAD = MC_TCP + 20 };

struct mc_lan_batch {
    struct mc_rx_frame *dst;
    unsigned hdr, mss;
    uint16_t last_id;
    struct mc_rx_frame saved;
};

static unsigned net16(const uint8_t *p)
{
    return (unsigned)p[0]<<8 | p[1];
}

static uint32_t net32(const uint8_t *p)
{
    return (uint32_t)net16(p)<<16 | net16(p+2);
}

static void put16(uint8_t *p, unsigned v)
{
    p[0] = v>>8;
    p[1] = v;
}

/* The maximum input here is one slot. Use bytes for unaligned fields. */
static uint16_t checksum(const uint8_t *p, unsigned n, uint32_t sum)
{
    for (; n >= 2; n -= 2, p += 2)
        sum += net16(p);
    if (n) sum += (unsigned)*p << 8;
    while (sum >> 16) sum = (sum & 65535U) + (sum >> 16);
    return (uint16_t)~sum;
}

static uint16_t tcp_checksum(const uint8_t *p, unsigned n)
{
    uint32_t sum = 6 + n - MC_TCP;
    for (int i = MC_IP+12; i < MC_TCP; i += 2)
        sum += net16(p+i);
    return checksum(p+MC_TCP, n-MC_TCP, sum);
}

/* IPv4 unicast, DF set, no IP options. Accept bare TCP or a single
 * timestamp option. A change in the timestamp ends the group. Even on
 * links with RX offload, independently validate both checksums before
 * modifying anything. Never repair or combine invalid input packets. */
static unsigned lan_headers(const struct mc_rx_frame *f, const uint8_t *guest)
{
    unsigned n = f->len;
    const uint8_t *p = f->data, *ip = p+MC_IP, *tcp = p+MC_TCP;
    if (n <= MC_PAYLOAD || n > ETH_FRAME_LEN ||
        (f->vnet[0] & ~VIRTIO_NET_HDR_F_DATA_VALID) || f->vnet[1] ||
        memcmp(p, guest, ETH_ALEN) || (p[ETH_ALEN] & 1) ||
        net16(p+12) != ETH_P_IP || ip[0] != 0x45 || ip[9] != 6 ||
        net16(ip+2) != n-MC_IP || net16(ip+6) != 0x4000 || ip[16] >= 224 ||
        (tcp[13] != 0x10 && tcp[13] != 0x18) || net16(tcp+18))
        return 0;
    unsigned hdr = MC_PAYLOAD;
    if (tcp[12] == 0x80 && n > hdr+12 && net32(tcp+20) == 0x0101080a)
        hdr += 12;
    else if (tcp[12] != 0x50)
        return 0;
    if (checksum(ip, 20, 0) || tcp_checksum(p, n)) return 0;
    return hdr;
}

static void lan_flush(struct mc_lan_batch *g)
{
    if (!g->dst) return;
    struct mc_rx_frame *s = &g->saved;
    if (s->len > g->hdr+g->mss) {
        struct virtio_net_hdr v = {
            .flags = VIRTIO_NET_HDR_F_DATA_VALID,
            .gso_type = VIRTIO_NET_HDR_GSO_TCPV4,
            .hdr_len = g->hdr, .gso_size = g->mss
        };
        uint8_t *p = s->data;
        memcpy(s->vnet, &v, sizeof(v));
        put16(p+MC_IP+2, s->len-MC_IP);
        put16(p+MC_IP+10, 0);
        put16(p+MC_IP+10, checksum(p+MC_IP, 20, 0));
        put16(p+MC_TCP+16, 0);
        put16(p+MC_TCP+16, tcp_checksum(p, s->len));
    }
    memcpy(g->dst, s, MC_RX_HEADER+s->len);
    g->dst = NULL;
}

/* Compare both endpoints, ACK, advertised window, TTL, traffic class,
 * options and all invariant header fields. A short segment or PSH may
 * finish a group, but no following packet can join across that boundary.
 * Return one only if the caller can reuse the current free ring slot. */
static int lan_receive(struct mc_lan_batch *g, struct mc_rx_frame *dst,
                       const struct mc_rx_frame *f, const uint8_t *guest)
{
    unsigned hdr = lan_headers(f, guest);
    unsigned payload = f->len-hdr;
    const uint8_t *p = f->data;
    uint8_t *a = g->saved.data;
    unsigned id = hdr ? net16(p+MC_IP+4) : 0;
    if (g->dst && hdr && hdr == g->hdr && payload <= g->mss &&
        g->saved.len+payload <= MC_RX_STRIDE-MC_RX_HEADER &&
        (id == (uint16_t)(g->last_id+1) || (!id && !g->last_id)) &&
        net32(p+MC_TCP+4) == net32(a+MC_TCP+4) + (g->saved.len-hdr) &&
        !memcmp(p, a, MC_IP+2) && !memcmp(p+MC_IP+6, a+MC_IP+6, 4) &&
        !memcmp(p+MC_IP+12, a+MC_IP+12, 12) && !memcmp(p+MC_TCP+8, a+MC_TCP+8, 5) &&
        net16(p+MC_TCP+14) == net16(a+MC_TCP+14) &&
        !memcmp(p+MC_PAYLOAD, a+MC_PAYLOAD, hdr-MC_PAYLOAD)) {
        memcpy(a+g->saved.len, p+hdr, payload);
        g->saved.len += payload;
        a[MC_TCP+13] = p[MC_TCP+13];
        g->last_id = id;
        if (payload != g->mss || (p[MC_TCP+13] & 8)) lan_flush(g);
        return 1;
    }
    lan_flush(g);
    if (hdr && payload >= 512 && p[MC_TCP+13] == 0x10) {
        g->dst = dst;
        g->hdr = hdr;
        g->mss = payload;
        g->last_id = id;
        memcpy(&g->saved, f, MC_RX_HEADER+f->len);
    } else {
        memcpy(dst, f, MC_RX_HEADER+f->len);
    }
    return 0;
}
#endif
