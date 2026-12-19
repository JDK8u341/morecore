// SPDX-License-Identifier: Apache-2.0
// Bounded disk, private TCP, and opt-in direct LAN tests.
// The same source is compiled for the RV32 guest and for the ARM host.
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/magic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/vfs.h>
#include <time.h>
#include <unistd.h>

enum { MIB = 1 << 20, BLOCK = 128 << 10 };
static uint32_t *data;
static size_t bytes;

static void fail(const char *msg)
{
    perror(msg);
    exit(1);
}

static double now(void)
{
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) fail("clock");
    return t.tv_sec + 1e-9 * t.tv_nsec;
}

static uint32_t pattern(uint32_t i)
{
    return 0x73d40f05U ^ (i * 0x9e3779b9U);
}

static void verify(void)
{
    for (size_t i = 0; i < bytes / 4; ++i) {
        if (data[i] != pattern(i)) {
            fprintf(stderr, "corrupt transfer at word %zu\n", i);
            exit(1);
        }
    }
}

static void disk(int overlay)
{
    struct stat dev, file;
    struct statvfs space;
    if (stat("/dev/mcd0", &dev) || stat("/persist", &file) || statvfs("/persist", &space))
        fail("persistent storage");
    if (!S_ISBLK(dev.st_mode) || file.st_dev != dev.st_rdev ||
        (uint64_t)space.f_bavail * space.f_frsize < bytes + 8*MIB) {
        fputs("Need /dev/mcd0 on /persist with 8 MiB additional headroom\n", stderr);
        exit(1);
    }
    struct statfs root;
    if (overlay && (statfs("/", &root) || (unsigned)root.f_type != OVERLAYFS_SUPER_MAGIC ||
                    root.f_blocks != space.f_blocks)) {
        fputs("Expected a persistent MoreCore overlay root\n", stderr);
        exit(1);
    }
    char path[40];
    snprintf(path, sizeof(path), "%s/.mcio.XXXXXX", overlay ? "" : "/persist");
    int fd = mkostemp(path, O_DIRECT | O_CLOEXEC);
    if (fd < 0) fail("O_DIRECT temporary file");
    if (unlink(path)) fail("unlink");
    double start = now();
    for (size_t i = 0; i < bytes; i += BLOCK)
        if (pwrite(fd, data + i/4, BLOCK, i) != BLOCK) fail("pwrite");
    if (fdatasync(fd)) fail("fdatasync");
    double written = now() - start;
    memset(data, 0, bytes);
    start = now();
    for (size_t i = 0; i < bytes; i += BLOCK)
        if (pread(fd, data + i/4, BLOCK, i) != BLOCK) fail("pread");
    double readtime = now() - start;
    if (close(fd)) fail("close");
    verify();
    printf("MC %s PASS %zu MiB PL O_DIRECT 128 KiB write+fdatasync=%.2f read=%.2f MiB/s (PS cached)\n",
           overlay ? "root" : "disk", bytes/MIB, bytes/MIB/written, bytes/MIB/readtime);
}

static void transfer(int fd, void *buf, size_t len, int output)
{
    unsigned char *p = buf;
    while (len) {
        ssize_t n = output ? send(fd, p, len, MSG_NOSIGNAL) : recv(fd, p, len, 0);
        if (n < 0 && errno == EINTR) continue;
        if (!n) errno = EPIPE;
        if (n <= 0) fail(output ? "send" : "recv");
        p += n;
        len -= n;
    }
}

static void network(unsigned port, int lan)
{
    struct sockaddr_in arm = { .sin_family = AF_INET, .sin_port = htons(port) };
    struct sockaddr_in pl = { .sin_family = AF_INET };
    struct sockaddr_in peer;
    socklen_t len = sizeof(peer);
    /* The listening endpoint is the PS for the private test, or the
     * PL guest for LAN. For LAN, bind only to this SSH session's IPv4
     * address and accept only its peer. Never start a persistent server. */
    if (lan) {
        const char *connection = getenv("SSH_CONNECTION");
        char remote[16], local[16], extra;
        unsigned rp, lp;
        if (!connection ||
            sscanf(connection, "%15[0-9.] %5u %15[0-9.] %5u%c",
                   remote, &rp, local, &lp, &extra) != 4 ||
            !rp || rp > 65535 || !lp || lp > 65535 ||
            inet_pton(AF_INET, local, &arm.sin_addr) != 1 ||
            inet_pton(AF_INET, remote, &pl.sin_addr) != 1 ||
            !arm.sin_addr.s_addr || !pl.sin_addr.s_addr) {
            fputs("LAN test requires a direct IPv4 SSH connection\n", stderr);
            exit(2);
        }
    } else {
        inet_pton(AF_INET, "10.88.0.1", &arm.sin_addr);
        inet_pton(AF_INET, "10.88.0.2", &pl.sin_addr);
    }
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) fail("socket");
    alarm(lan ? 45 : 120);
    uint32_t msg = bytes;
    if (port) {
        if (bind(fd, (void *)&pl, sizeof(pl)) || connect(fd, (void *)&arm, sizeof(arm)))
            fail("connect to PS");
        transfer(fd, &msg, sizeof(msg), 1);
        transfer(fd, data, bytes, 0);
        transfer(fd, &msg, sizeof(msg), 1);
        verify();
        // Signal readiness, then wait for the timed return leg.
        transfer(fd, &msg, sizeof(msg), 1);
        transfer(fd, &msg, sizeof(msg), 0);
        if (msg != bytes) exit(1);
        transfer(fd, data, bytes, 1);
        puts("MC private TCP guest PASS");
    } else {
        if (bind(fd, (void *)&arm, sizeof(arm)) || listen(fd, 1) ||
            getsockname(fd, (void *)&peer, &len)) fail("listen for test");
        printf("%u\n", ntohs(peer.sin_port));
        fflush(stdout);
        int s = accept(fd, (void *)&peer, &len);
        if (s < 0) fail("accept");
        if (peer.sin_addr.s_addr != pl.sin_addr.s_addr) exit(1);
        transfer(s, &msg, sizeof(msg), 0);
        if (msg != bytes) exit(1);
        double start = now();
        transfer(s, data, bytes, 1);
        transfer(s, &msg, sizeof(msg), 0);
        double forward = now() - start;
        if (msg != bytes) exit(1);
        memset(data, 0, bytes);
        transfer(s, &msg, sizeof(msg), 0);
        if (msg != bytes) exit(1);
        start = now();
        transfer(s, &msg, sizeof(msg), 1);
        transfer(s, data, bytes, 0);
        double reverse = now() - start;
        verify();
        close(s);
        printf(lan ? "MC LAN TCP PASS %zu MiB PL-to-PC=%.2f PC-to-PL=%.2f MiB/s\n" :
                     "MC private TCP PASS %zu MiB PS-to-PL=%.2f PL-to-PS=%.2f MiB/s\n",
               bytes/MIB, bytes/MIB/forward, bytes/MIB/reverse);
    }
    alarm(0);
    close(fd);
}

int main(int argc, char **argv)
{
    char *end;
    if (argc < 3 || argc > 4) goto usage;
    unsigned long mib = strtoul(argv[2], &end, 10);
    if (*end || !mib || mib > 16) goto usage;
    unsigned long port = 0;
    int overlay = !strcmp(argv[1], "root");
    int storage = overlay || !strcmp(argv[1], "disk"), lan = !strcmp(argv[1], "lan");
    if (argc == 4) {
        if (strcmp(argv[1], "pl")) goto usage;
        port = strtoul(argv[3], &end, 10);
        if (*end || !port || port > 65535) goto usage;
    } else if (!storage && !lan && strcmp(argv[1], "ps")) goto usage;
    bytes = mib * MIB;
    int rc = posix_memalign((void **)&data, 4096, bytes);
    if (rc) { errno = rc; fail("allocation"); }
    if (!port)
        for (size_t i = 0; i < bytes / 4; ++i) data[i] = pattern(i);
    if (storage) disk(overlay);
    else network(port, lan);
    free(data);
    return 0;
usage:
    fputs("usage: mcio disk|root|ps|lan MiB | mcio pl MiB PS_PORT (1..16 MiB)\n", stderr);
    return 2;
}
