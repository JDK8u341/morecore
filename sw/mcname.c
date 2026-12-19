// SPDX-License-Identifier: Apache-2.0
// Small IPv4 host publisher for the PL LAN. Only the two literal names
// below, only eth0's own DHCP address. No forwarding or wildcard answers.
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <net/if.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/random.h>
#include <time.h>
#include <unistd.h>

static volatile sig_atomic_t exiting;
static struct in_addr address, mask;
struct publisher {
    const char *name, *group;
    uint16_t port;
    int fd;
    struct sockaddr_in multicast;
    int conflict;
    uint16_t id;
};
static struct publisher hosts[] = {
    { .name="morecore.local", .group="224.0.0.251", .port=5353 },
    { .name="morecore", .group="224.0.0.252", .port=5355 },
};
static void stop(int sig) { (void)sig; exiting = 1; }
static void fail(const char *s) { perror(s); exit(1); }
static uint16_t get16(const uint8_t *p) { return (p[0] << 8) | p[1]; }
static void put16(uint8_t *p, uint16_t n) { p[0] = n >> 8; p[1] = n; }
static int64_t ms(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static void setup(struct publisher *h)
{
    struct ifreq req = { .ifr_name="eth0" };
    int ttl = h->port == 5353 ? 255 : 1, one = 1, zero = 0;
    struct sockaddr_in local = { .sin_family=AF_INET, .sin_port=htons(h->port) };
    struct ip_mreq join = {0};
    h->multicast = local;
    inet_pton(AF_INET, h->group, &h->multicast.sin_addr);
    h->fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (h->fd < 0 || ioctl(h->fd, SIOCGIFADDR, &req)) fail("eth0 address");
    memcpy(&address, req.ifr_addr.sa_data + 2, 4);
    if (ioctl(h->fd, SIOCGIFNETMASK, &req)) fail("eth0 mask");
    memcpy(&mask, req.ifr_netmask.sa_data + 2, 4);
    join.imr_multiaddr = h->multicast.sin_addr;
    join.imr_interface = address;
    if (setsockopt(h->fd, SOL_SOCKET, SO_BINDTODEVICE, "eth0", 5) ||
        setsockopt(h->fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one)) ||
        setsockopt(h->fd, IPPROTO_IP, IP_TTL, &ttl, sizeof(ttl)) ||
        setsockopt(h->fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, sizeof(ttl)) ||
        setsockopt(h->fd, IPPROTO_IP, IP_MULTICAST_IF, &address, sizeof(address)) ||
        setsockopt(h->fd, IPPROTO_IP, IP_MULTICAST_LOOP, &zero, sizeof(zero)) ||
        bind(h->fd, (void *)&local, sizeof(local)) ||
        setsockopt(h->fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &join, sizeof(join)))
        fail("name publication");
}

/* Parse bounded DNS labels, allowing only backward compression pointers.
 * No data from the network is copied into a response. */
static int name_at(const uint8_t *buf, size_t size, size_t *off, const char *want)
{
    size_t i = *off, end = 0, expanded = 0, j = 0;
    unsigned links = 0;
    int same = 1;
    while (i < size) {
        unsigned n = buf[i++];
        if (!n) {
            *off = end ? end : i;
            return same && !want[j];
        }
        if ((n & 0xc0) == 0xc0) {
            if (i >= size || ++links > 12) return -1;
            unsigned target = ((n & 63) << 8) | buf[i++];
            if (target < 12 || target >= i-2) return -1;
            if (!end) end = i;
            i = target;
            continue;
        }
        if (n > 63 || n > size-i || (expanded += n + 1) > 254) return -1;
        if (same && j && want[j++] != '.') same = 0;
        for (unsigned k = 0; k < n; ++k) {
            unsigned ch = buf[i++];
            if (ch >= 'A' && ch <= 'Z') ch += 'a' - 'A';
            if (same && (!want[j] || want[j] == '.' || want[j++] != ch)) same = 0;
        }
    }
    return -1;
}

enum action { PROBE, ANNOUNCE, GOODBYE, REPLY };
static void send_record(struct publisher *h, enum action act,
                        const struct sockaddr_in *to, uint16_t id, uint16_t type)
{
    static const uint8_t name[] = "\010morecore\005local";
    uint8_t msg[96] = {0};
    int mdns = h->port == 5353;
    int legacy = ntohs(to->sin_port) != h->port;
    int question = act == PROBE || !mdns || legacy;
    size_t n = mdns ? sizeof(name) : 10, pos = 12;
    put16(msg, id);
    put16(msg+2, act == PROBE ? 0 : mdns ? 0x8400 : 0x8000);
    put16(msg+4, question);
    put16(msg+6, act != PROBE);
    put16(msg+8, act == PROBE && mdns);
    if (question) {
        memcpy(msg+pos, name, n-1);
        pos += n;
        put16(msg+pos, type);
        put16(msg+pos+2, mdns && act == PROBE ? 0x8001 : 1);
        pos += 4;
    }
    if (act != PROBE || mdns) {
        memcpy(msg+pos, name, n-1);
        pos += n;
        put16(msg+pos, 1);
        put16(msg+pos+2, mdns && !legacy && act != PROBE ? 0x8001 : 1);
        msg[pos+7] = act == GOODBYE ? 0 : mdns ? (legacy ? 10 : 120) : 30;
        put16(msg+pos+8, 4);
        memcpy(msg+pos+10, &address, 4);
        pos += 14;
    }
    sendto(h->fd, msg, pos, 0, (const void *)to, sizeof(*to));
}

static void receive(struct publisher *h, int probing)
{
    uint8_t data[4096];
    struct sockaddr_in from;
    socklen_t sl = sizeof(from);
    ssize_t nr = recvfrom(h->fd, data, sizeof(data), MSG_TRUNC, (void *)&from, &sl);
    if (nr < 12 || (size_t)nr > sizeof(data) || from.sin_addr.s_addr == address.s_addr ||
        ((from.sin_addr.s_addr ^ address.s_addr) & mask.s_addr) || !from.sin_port)
        return;
    size_t size = nr, off = 12;
    unsigned flags = get16(data+2), qd = get16(data+4), an = get16(data+6);
    unsigned ns = get16(data+8), type = 0;
    int mdns = h->port == 5353, response = flags & 0x8000, qu = 0;
    if ((flags & 0x780f) || qd > 32 || an+ns > 96 || (!mdns && qd != 1)) return;
    if (!mdns && ((flags & 0x0400) || (response && get16(data) != h->id))) return;
    for (unsigned i = 0; i < qd; ++i) {
        int match = name_at(data, size, &off, h->name);
        if (match < 0 || off+4 > size) return;
        unsigned t = get16(data+off), cl = get16(data+off+2);
        if (match && (t == 1 || t == 255) && (cl & 0x7fff) == 1) {
            type = t;
            qu = !!(cl & 0x8000);
        }
        off += 4;
    }
    for (unsigned i = 0; i < an+ns; ++i) {
        int match = name_at(data, size, &off, h->name);
        if (match < 0 || off+10 > size) return;
        unsigned len = get16(data+off+8);
        if (len > size-off-10) return;
        if (match && len == 4 && get16(data+off) == 1 && (get16(data+off+2) & 0x7fff) == 1) {
            int cmp = memcmp(data+off+10, &address, 4);
            uint32_t ttl = ((uint32_t)get16(data+off+4) << 16) | get16(data+off+6);
            if (ttl && cmp && ((response && i < an) ||
                (probing && !response && i >= an && cmp > 0))) {
                if (!h->conflict) fprintf(stderr, "%s already in use, publication disabled\n", h->name);
                h->conflict = 1;
            }
            if (!response && mdns && !cmp && ttl >= 60 && i < an) return;
        }
        off += 10 + len;
    }
    if (!type || probing || response || h->conflict) return;
    int legacy = !mdns || ntohs(from.sin_port) != h->port;
    send_record(h, REPLY, (legacy || qu) ? &from : &h->multicast, legacy ? get16(data) : 0, type);
}

static void listen_until(int64_t deadline, int probing)
{
    struct pollfd fds[2] = {{hosts[0].fd, POLLIN, 0}, {hosts[1].fd, POLLIN, 0}};
    while (!exiting) {
        int64_t wait = deadline ? deadline-ms() : -1;
        if (deadline && wait <= 0) return;
        int rc = poll(fds, 2, wait);
        if (rc < 0 && errno != EINTR) fail("poll");
        if (rc <= 0) continue;
        for (int i=0; i<2; i++)
            if (fds[i].revents & POLLIN) receive(&hosts[i], probing);
    }
}

int main(void)
{
    uint16_t random[2];
    if (getrandom(random, sizeof(random), 0) != sizeof(random)) fail("random");
    signal(SIGTERM, stop);
    signal(SIGINT, stop);
    setup(&hosts[0]);
    setup(&hosts[1]);
    hosts[1].id = random[1];
    listen_until(ms()+random[0]%251, 1);
    for (int j=0; j<3 && !exiting; j++) {
        for (int i=0; i<2; i++)
            if (!hosts[i].conflict)
                send_record(&hosts[i], PROBE, &hosts[i].multicast, hosts[i].id, 255);
        listen_until(ms()+250, 1);
    }
    for (int j=0; j<2 && !exiting; j++) {
        if (!hosts[0].conflict)
            send_record(&hosts[0], ANNOUNCE, &hosts[0].multicast, 0, 1);
        if (!j) listen_until(ms()+1000, 0);
    }
    if (!exiting) {
        for (int i=0; i<2; i++)
            if (!hosts[i].conflict) fprintf(stderr, "%s %s\n", hosts[i].name, inet_ntoa(address));
        listen_until(0, 0);
    }
    if (!hosts[0].conflict)
        send_record(&hosts[0], GOODBYE, &hosts[0].multicast, 0, 1);
    return 0;
}
