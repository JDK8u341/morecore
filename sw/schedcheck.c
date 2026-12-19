// SPDX-License-Identifier: Apache-2.0
// A burst of independent Linux threads. CPU snapshots measure placement,
// not utilization or throughput. Each measured round includes both barriers.
#define _GNU_SOURCE
#include <errno.h>
#include <inttypes.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

enum { N = 32, ROUNDS = 12, ITER = 65536 };
static cpu_set_t allowed;
static pthread_barrier_t gate;
struct sample {
    _Alignas(64) uint32_t first, last, result;
};
static struct sample samples[N];

static void check(int code, const char *op)
{
    if (code) {
        fprintf(stderr, "schedcheck: %s: %s\n", op, strerror(code));
        exit(1);
    }
}

static uint64_t micros(void)
{
    struct timespec t;
    check(clock_gettime(CLOCK_MONOTONIC_RAW, &t) ? errno : 0, "clock");
    return (uint64_t)t.tv_sec*1000000 + t.tv_nsec/1000;
}

static uint32_t current(void)
{
    int cpu = sched_getcpu();
    if (cpu < 0 || cpu >= N || !CPU_ISSET(cpu, &allowed)) check(EINVAL, "unexpected CPU");
    return UINT32_C(1) << cpu;
}

static void sync_team(void)
{
    int rc = pthread_barrier_wait(&gate);
    if (rc != PTHREAD_BARRIER_SERIAL_THREAD) check(rc, "barrier");
}

static void run(unsigned id, unsigned r)
{
    sync_team();
    uint32_t x = (r+1)*N + id;
    samples[id].first = current();
    for (unsigned i = 0; i < ITER; ++i) x = x*1664525u + 1013904223u;
    samples[id].last = current();
    samples[id].result = x;
    sync_team();
}

static void *thread(void *arg)
{
    unsigned id = (unsigned)(uintptr_t)arg;
    cpu_set_t set;
    check(sched_getaffinity(0, sizeof set, &set) ? errno : 0, "helper mask");
    if (!CPU_EQUAL(&set, &allowed)) check(EINVAL, "affinity changed");
    for (unsigned r = 0; r < ROUNDS; ++r) run(id, r);
    return NULL;
}

int main(int argc, char **argv)
{
    alarm(90);
    check(sched_getaffinity(0, sizeof allowed, &allowed) ? errno : 0, "allowed CPUs");
    unsigned count = CPU_COUNT(&allowed);
    if (argc == 2) {
        char *end;
        unsigned long n = strtoul(argv[1], &end, 10);
        if (*end || n > N || !n) return 2;
        count = n;
    } else if (argc != 1 || !count || count > N) return 2;
    // Compose the affine map for ITER steps without using the timed loop.
    uint32_t scale = 1664525u, add = 1013904223u;
    for (unsigned n = 1; n < ITER; n *= 2) {
        add = (scale+1)*add;
        scale *= scale;
    }
    pthread_t tids[N];
    check(pthread_barrier_init(&gate, NULL, count), "barrier init");
    uint64_t start = micros(), elapsed[ROUNDS];
    for (unsigned i = 1; i < count; ++i)
        check(pthread_create(&tids[i], NULL, thread, (void *)(uintptr_t)i), "create");
    uint64_t setup = micros()-start;
    unsigned distinct = 0;
    uint32_t seen = 0;
    for (unsigned r = 0; r < ROUNDS; ++r) {
        start = micros();
        run(0,r);
        elapsed[r] = micros()-start;
        uint32_t mask = 0;
        for (unsigned i = 0; i < count; ++i) {
            if (samples[i].result != scale*((r+1)*N+i) + add) check(ERANGE, "result");
            mask |= samples[i].first;
            seen |= samples[i].last;
        }
        distinct += __builtin_popcount(mask);
        seen |= mask;
    }
    start = micros();
    for (unsigned i = 1; i < count; ++i) check(pthread_join(tids[i], NULL), "join");
    check(pthread_barrier_destroy(&gate), "destroy");
    uint64_t close = micros()-start;
    printf("SCHED PASS workers=%u allowed=%d rounds=%d seen=%08" PRIx32
           " start_cpus_sum=%u setup_us=%" PRIu64 " close_us=%" PRIu64 " work_us=",
           count, CPU_COUNT(&allowed), ROUNDS, seen, distinct, setup, close);
    for (unsigned r = 0; r < ROUNDS; ++r) printf("%s%" PRIu64, r?",":"", elapsed[r]);
    puts("");
    return 0;
}
