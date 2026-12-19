// SPDX-License-Identifier: Apache-2.0
// Exercise each RV32M instruction explicitly on every allowed Linux CPU.
// The reference uses addition, subtraction, shifts and comparisons.
#define _GNU_SOURCE
#include <inttypes.h>
#include <fcntl.h>
#include <sys/ioctl.h>
#include "mc_platform.h"
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/auxv.h>
#include <unistd.h>

static const uint32_t edges[] = {
    0, 1, 2, 3, 7, 17, 65535, 65536, 0x7fffffff, 0x80000000, 0x80000001,
    0xfffffffe, 0xffffffff, 0xaaaaaaaa, 0x55555555, 0xfedcba98
};
enum { N = sizeof(edges)/sizeof(edges[0]), RANDOM_CASES = 1024 };
struct results {
    unsigned cpu, pairs, errors;
};
static int check_dot;
static uint32_t half_product(int16_t a, int16_t b)
{
    uint32_t v = 0, x = (uint32_t)(int32_t)a;
    uint16_t y = b < 0 ? (uint16_t)(-b) : (uint16_t)b;
    for (unsigned i = 0; i < 16; ++i)
        if (y & (1U << i)) v += x << i;
    return b < 0 ? 0U-v : v;
}

static uint32_t magnitude(uint32_t a)
{
    return a >> 31 ? 0U-a : a;
}

static void quotient(uint32_t x, uint32_t y, uint32_t *q, uint32_t *r)
{
    *q = 0;
    *r = 0;
    for (unsigned i = 32; i-- > 0;) {
        *r = (*r << 1) | ((x >> i) & 1U);
        if (*r >= y) {
            *r -= y;
            *q |= 1U << i;
        }
    }
}

static void check(struct results *w, uint32_t x, uint32_t y)
{
    uint64_t product = 0;
    uint32_t uq, ur, sq, sr, got;
    for (unsigned i = 0; i < 32; ++i)
        if (y & (1U << i)) product += (uint64_t)x << i;
    uint32_t high = product >> 32;
    uint32_t mixed = high - ((x >> 31) ? y : 0);
    uint32_t both = mixed - ((y >> 31) ? x : 0);
    quotient(x, y, &uq, &ur);
    quotient(magnitude(x), magnitude(y), &sq, &sr);
    if (y && ((x ^ y) >> 31)) sq = 0U-sq;
    if (x >> 31) sr = 0U-sr;
#define CHECK(op, reference) do { \
    __asm__ volatile(#op " %0,%1,%2" : "=r"(got) : "r"(x), "r"(y)); \
    uint32_t want = (reference); \
    if (got != want) { \
        if (!w->errors) \
            fprintf(stderr, "CPU %u " #op " %08x %08x got=%08x expected=%08x\n", \
                    w->cpu, x, y, got, want); \
        ++w->errors; \
    } \
} while (0)
    CHECK(mul, (uint32_t)product);
    CHECK(mulh, both);
    CHECK(mulhsu, mixed);
    CHECK(mulhu, high);
    CHECK(div, sq);
    CHECK(divu, uq);
    CHECK(rem, sr);
    CHECK(remu, ur);
#undef CHECK
    if (check_dot) {
        uint32_t want = half_product(x, y) + half_product(x >> 16, y >> 16);
        __asm__ volatile(".insn r 0x0b,0,0,%0,%1,%2" : "=r"(got) : "r"(x), "r"(y));
        if (got != want) {
            if (!w->errors)
                fprintf(stderr, "CPU %u DOT16 %08x %08x got=%08x expected=%08x\n",
                        w->cpu, x, y, got, want);
            ++w->errors;
        }
    }
    w->pairs++;
}

static uint32_t next_word(uint32_t *state)
{
    uint32_t x = *state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    return *state = x;
}

static void *worker(void *arg)
{
    struct results *w = arg;
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(w->cpu, &set);
    if (sched_setaffinity(0, sizeof(set), &set) || sched_getcpu() != (int)w->cpu) {
        fprintf(stderr, "cannot bind to CPU %u\n", w->cpu);
        w->errors++;
        return NULL;
    }
    for (unsigned i = 0; i < N; ++i)
        for (unsigned j = 0; j < N; ++j)
            check(w, edges[i], edges[j]);
    uint32_t state = 0xcafe891dU ^ w->cpu;
    for (unsigned k = 0; k < RANDOM_CASES; ++k) {
        uint32_t x = next_word(&state);
        check(w, x, next_word(&state));
    }
    return NULL;
}

int main(void)
{
    cpu_set_t set;
    struct results w[32] = {0};
    pthread_t threads[32];
    if (sched_getaffinity(0, sizeof(set), &set)) { perror("affinity"); return 1; }
    int fd = open("/dev/mcshm", O_RDWR|O_CLOEXEC);
    if (fd >= 0) {
        struct mc_stats stats;
        if (!ioctl(fd, MC_STATS, &stats)) check_dot = !!(stats.features & MC_F_DOT16);
        close(fd);
    }
    unsigned n = 0, pairs = 0, errors = 0;
    for (unsigned cpu = 0; cpu < CPU_SETSIZE; ++cpu) {
        if (!CPU_ISSET(cpu, &set)) continue;
        if (n == 32) return 1;
        w[n].cpu = cpu;
        int rc = pthread_create(&threads[n], NULL, worker, w+n);
        if (rc) { fprintf(stderr, "pthread_create: %s\n", strerror(rc)); return 1; }
        ++n;
    }
    for (unsigned i = 0; i < n; ++i) {
        if (pthread_join(threads[i], NULL)) return 1;
        pairs += w[i].pairs;
        errors += w[i].errors;
    }
    unsigned long hwcap = getauxval(AT_HWCAP);
    printf("RV32M HWCAP=%s  MUL MULH MULHSU MULHU DIV DIVU REM REMU\n",
           (hwcap & (1UL << ('M'-'A'))) ? "M" : "absent");
    if (!(hwcap & (1UL << ('M'-'A'))) || !n || errors ||
        pairs != n*(N*N+RANDOM_CASES)) return 1;
    if (check_dot) printf("DOT16 PASS %u CPUs, %u instruction checks\n", n, pairs);
    printf("RV32M PASS %u CPUs, %u pairs, %u instruction checks\n", n, pairs, pairs*8);
    return 0;
}
