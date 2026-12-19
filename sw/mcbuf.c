// SPDX-License-Identifier: GPL-2.0
// PL application and regression test for contiguous, mmap'd PS buffers.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include "mc_platform.h"

static void fail(const char *msg)
{
    perror(msg);
    exit(1);
}

static int device(void)
{
    int fd = open("/dev/mcshm", O_RDWR | O_CLOEXEC);
    if (fd < 0) fail("open mcshm");
    return fd;
}

static double now(void)
{
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) fail("clock");
    return t.tv_sec + t.tv_nsec * 1e-9;
}

static void expect(int rc, int err)
{
    if (rc != -1 || errno != err) {
        fprintf(stderr, "unexpected result %d, errno %d, wanted %d\n", rc, errno, err);
        exit(1);
    }
}

static void limits(void)
{
    int a = device(), b = device();
    struct mc_buffer info, x = {0}, y = { .bytes = 1 };
    struct mc_range r = { .offset = 4095, .bytes = 2 };
    struct mc_job invalid = { .op = MC_INVERT, .bytes = 4097 };
    struct mc_completion reply = {0};
    expect(ioctl(a, MC_COMPLETE, &reply), EINVAL);
    if (ioctl(a, MC_POOL, &info)) fail("MC_POOL");
    printf("PS user pool %u MiB at +0x%x\n", info.bytes / MC_MIB, info.offset);
    expect(ioctl(a, MC_ALLOC, &x), EINVAL);
    x.bytes = UINT32_MAX;
    expect(ioctl(a, MC_ALLOC, &x), EINVAL);
    x.bytes = 1;
    if (ioctl(a, MC_ALLOC, &x) || x.bytes != 4096 || x.offset < MC_RESERVED)
        fail("single-page reservation");
    expect(ioctl(a, MC_ALLOC, &x), EBUSY);
    expect(ioctl(a, MC_SYNC, &r), EINVAL);
    expect(ioctl(a, MC_SUBMIT, &invalid), EINVAL);
    invalid.bytes = 1;
    expect(ioctl(a, MC_SUBMIT, &invalid), EINVAL);
    invalid.bytes = 4;
    invalid.op = MC_ZERO;
    expect(ioctl(a, MC_SUBMIT, &invalid), EINVAL);
    if (mmap(NULL, 8192, PROT_READ, MAP_SHARED, a, 0) != MAP_FAILED ||
        mmap(NULL, 4096, PROT_READ, MAP_SHARED, a, 4096) != MAP_FAILED ||
        mmap(NULL, 4096, PROT_READ | PROT_EXEC, MAP_SHARED, a, 0) != MAP_FAILED ||
        mmap(NULL, 4096, PROT_READ, MAP_PRIVATE, a, 0) != MAP_FAILED)
        fail("unsafe mapping accepted");
    uint32_t *p = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, a, 0);
    if (p == MAP_FAILED) fail("mapping");
    expect(mprotect(p, 4096, PROT_READ | PROT_EXEC), EACCES);
    *p = 0x1234abcd;
    close(a);
    if (ioctl(b, MC_ALLOC, &y) || x.offset == y.offset || *p != 0x1234abcd)
        fail("VMA lifetime");
    close(b);
    munmap(p, 4096);
    b = device();
    if (ioctl(b, MC_ALLOC, &y)) fail("reallocation");
    p = mmap(NULL, 4096, PROT_READ, MAP_SHARED, b, 0);
    if (p == MAP_FAILED || *p) fail("buffer not zeroed");
    munmap(p, 4096);
    close(b);
    puts("MC limits PASS");
}

static int compare_us(const void *a, const void *b)
{
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

/* Include the ioctl, cache handoff, ARM sum, reply and resume time.
 * A pause before each request exercises the idle wakeup path. */
static void latency(void)
{
    int fd = device();
    struct mc_buffer b = { .bytes = 4096 };
    if (ioctl(fd, MC_ALLOC, &b)) fail("MC_ALLOC");
    uint32_t *p = mmap(NULL, b.bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (p == MAP_FAILED) fail("mmap");
    uint32_t sum = 0;
    for (int i = 1; i < 1024; ++i)
        sum += (p[i] = (unsigned)i * 0x9e3779b1U);
    for (int idle = 0; idle < 2; ++idle) {
        double us[256];
        unsigned n = idle ? 128 : 256;
        for (unsigned i = 0; i < n; ++i) {
            if (idle) usleep(20000);
            struct mc_job job = { .op = MC_SUM, .bytes = 4096 };
            p[0] = i + (unsigned)idle * 256;
            double start = now();
            if (ioctl(fd, MC_SUBMIT, &job)) fail("MC_SUBMIT");
            us[i] = (now() - start) * 1e6;
            if (sum + p[0] != job.result) {
                fprintf(stderr, "Unexpected ARM sum at request %u\n", i);
                exit(1);
            }
        }
        qsort(us, n, sizeof(*us), compare_us);
        printf("MC 4 KiB %s PASS n=%u p50_us=%.1f p95_us=%.1f max_us=%.1f\n",
               idle ? "idle" : "burst", n, (us[n/2-1] + us[n/2])/2,
               us[(95*n+99)/100-1], us[n-1]);
    }
    munmap(p, b.bytes);
    close(fd);
}

int main(int argc, char **argv)
{
    if (argc == 2 && !strcmp(argv[1], "latency")) {
        latency();
        return 0;
    }
    if (argc == 2 && !strcmp(argv[1], "status")) {
        struct mc_stats st;
        int fd=device();
        if (ioctl(fd,MC_STATS,&st)) fail("MC_STATS");
        printf("PS normal=%u MiB HP0=%u MiB free=%u KiB flags=0x%x irq=%u events=%u\n",
               st.ram_mib,st.shared_bytes/MC_MIB,st.free_bytes/1024,st.features,st.irq,st.events);
        close(fd);
        return 0;
    }
    if (argc == 2 && !strcmp(argv[1], "test")) {
        limits();
        return 0;
    }
    char *tail;
    unsigned long mib = argc == 2 ? strtoul(argv[1], &tail, 10) : 0;
    if (!mib || mib >= MC_MAX_MIB || *tail) {
        fprintf(stderr, "usage: mcbuf status | test | latency | MIB\n");
        return 2;
    }
    int fd = device();
    struct mc_buffer b = { .bytes = mib * MC_MIB };
    double t = now();
    if (ioctl(fd, MC_ALLOC, &b)) fail("MC_ALLOC");
    uint32_t *p = mmap(NULL, b.bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (p == MAP_FAILED) fail("mmap");
    double allocated = now();
    printf("MC allocated %lu MiB offset=0x%x time=%.3f s\n", mib, b.offset, allocated - t);
    uint32_t sum = 0;
    for (uint32_t i = 0; i < b.bytes / 4; i++) {
        uint32_t v = (i * 0x9e3779b1U) ^ 0x941f43cbU;
        p[i] = v;
        sum += v;
    }
    struct mc_range r = { .bytes = b.bytes };
    if (ioctl(fd, MC_SYNC, &r)) fail("MC_SYNC");
    double filled = now();
    struct mc_job job = { .op = MC_INVERT, .bytes = b.bytes };
    if (ioctl(fd, MC_SUBMIT, &job)) fail("MC_SUBMIT");
    double inverted = now();
    if (sum != job.result) {
        fprintf(stderr, "ARM checksum %08x, expected %08x\n", job.result, sum);
        return 1;
    }
    for (uint32_t i = 0; i < b.bytes / 4; i++) {
        uint32_t v = ~((i * 0x9e3779b1U) ^ 0x941f43cbU);
        if (p[i] != v) {
            fprintf(stderr, "stale word %u, got %08x expected %08x\n", i, p[i], v);
            return 1;
        }
    }
    double checked = now();
    printf("MiB/s PL-fill+release=%.2f ARM-invert+handoff=%.2f PL-read+verify=%.2f\n",
           mib / (filled - allocated), mib / (inverted - filled), mib / (checked - inverted));
    munmap(p, b.bytes);
    close(fd);
    printf("MC shared PASS %lu MiB checksum=%08x\n", mib, sum);
    return 0;
}
