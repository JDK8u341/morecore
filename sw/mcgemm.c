// SPDX-License-Identifier: Apache-2.0
// Complete PL-only dense matrix benchmark. The reference and checks
// are outside the measured call. Each call repacks both inputs.
#define _GNU_SOURCE
#include <errno.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "mc_gemm.h"

static uint64_t now(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC_RAW, &ts)) { perror("clock_gettime"); exit(1); }
    return (uint64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}

static unsigned number(const char *s, unsigned limit)
{
    char *end;
    unsigned long v = strtoul(s, &end, 10);
    if (!v || v > limit || *end || *s == '-') {
        fprintf(stderr, "Expected 1..%u, got %s\n", limit, s);
        exit(2);
    }
    return (unsigned)v;
}

static void check(int rc)
{
    if (rc) { fprintf(stderr, "mcgemm: %s\n", strerror(rc)); exit(1); }
}

static uint32_t seed = 17;
static int16_t random_word(void)
{
    seed ^= seed << 13;
    seed ^= seed >> 17;
    seed ^= seed << 5;
    return (int16_t)seed;
}

static void trial(unsigned m, unsigned k, unsigned n, unsigned threads, unsigned loops,
                  int full_reference)
{
    int16_t *a = malloc(m*k*sizeof(*a)), *b = malloc(k*n*sizeof(*b));
    uint32_t *out = malloc(m*n*sizeof(*out)), *ref = calloc(m*n, sizeof(*ref));
    if (!a || !b || !out || !ref) check(ENOMEM);
    if (full_reference) {
        for (unsigned i = 0; i < m*k; ++i) a[i] = random_word();
        for (unsigned i = 0; i < k*n; ++i) b[i] = random_word();
        a[0] = b[0] = INT16_MIN;
        for (unsigned i = 0; i < m; ++i)
            for (unsigned x = 0; x < k; ++x)
                for (unsigned j = 0; j < n; ++j)
                    ref[i*n+j] += (uint32_t)(a[i*k+x] * b[x*n+j]);
    } else {
        // Rank-two B. Compute every expected word independently in
        // O(mk+kn+mn). A is dense random signed 16-bit data.
        for (unsigned x = 0; x < k; ++x)
            for (unsigned j = 0; j < n; ++j)
                b[x*n+j] = ((int)(x%83)-41) * ((int)(j%113)-56) +
                           ((int)(x%127)-63) * ((int)(j%157)-78);
        for (unsigned i = 0; i < m; ++i) {
            uint32_t u = 0, v = 0;
            for (unsigned x = 0; x < k; ++x) {
                int16_t value = a[i*k+x] = random_word();
                u += (uint32_t)(value*((int)(x%83)-41));
                v += (uint32_t)(value*((int)(x%127)-63));
            }
            for (unsigned j = 0; j < n; ++j)
                ref[i*n+j] = u*(j%113-56) + v*(j%157-78);
        }
    }
    struct mc_gemm *plan;
    uint64_t start = now();
    check(mc_gemm_create(&plan, m, k, n, threads));
    uint64_t setup = now() - start;
    uint64_t times[64];
    for (unsigned r = 0; r < loops; ++r) {
        if (r) {
            unsigned row = r % m, x = r % k, idx = row*k+x;
            int16_t old = a[idx];
            a[idx] = (int16_t)~old;
            uint32_t diff = (uint32_t)(a[idx] - old);
            for (unsigned j = 0; j < n; ++j)
                ref[row*n+j] += diff*(uint32_t)b[x*n+j];
        }
        start = now();
        check(mc_gemm_run(plan, a, b, out));
        times[r] = now() - start;
        if (memcmp(ref, out, m*n*sizeof(*out))) {
            for (unsigned i = 0; i < m*n; ++i)
                if (ref[i] != out[i]) {
                    fprintf(stderr, "GEMM mismatch %ux%ux%u workers=%u at %u,%u %08x != %08x\n",
                            m, k, n, threads, i/n, i%n, out[i], ref[i]);
                    exit(1);
                }
        }
    }
    start = now();
    mc_gemm_destroy(plan);
    uint64_t close = now() - start;
    printf("GEMM PASS m=%u k=%u n=%u workers=%u checked=%u setup_us=%" PRIu64
           " close_us=%" PRIu64 " call_us=", m, k, n, threads, m*n*loops, setup/1000, close/1000);
    for (unsigned r = 0; r < loops; ++r) printf("%s%" PRIu64, r?",":"", times[r]/1000);
    putchar('\n');
    fflush(stdout);
    free(a); free(b); free(ref); free(out);
}

int main(int argc, char **argv)
{
    if (argc == 2 && !strcmp(argv[1], "test")) {
        struct mc_gemm *p;
        if (mc_gemm_create(NULL, 1, 1, 1, 1) != EINVAL ||
            mc_gemm_create(&p, 0, 1, 1, 1) != EINVAL ||
            mc_gemm_create(&p, 1, 2049, 1, 1) != EINVAL ||
            mc_gemm_create(&p, 1, 1, 1, 33) != EINVAL ||
            mc_gemm_run(NULL, NULL, NULL, NULL) != EINVAL) return 1;
        const unsigned cases[][4] = {
            {1,1,1,1}, {2,17,3,4}, {31,16,29,2}, {7,33,99,3},
            {64,64,64,4}, {33,15,65,7}, {127,32,17,6}, {97,3,129,9},
            {129,97,79,13}, {161,39,193,26}, {13,2048,9,2}, {2048,1,2,4}
        };
        for (unsigned i = 0; i < sizeof(cases)/sizeof(*cases); ++i)
            trial(cases[i][0], cases[i][1], cases[i][2], cases[i][3], 3, 1);
        puts("PL GEMM scalar reference PASS");
        return 0;
    }
    if (argc != 5 && argc != 6) {
        fputs("mcgemm M K N WORKERS|auto [REPEATS]  |  mcgemm test\n", stderr);
        return 2;
    }
    unsigned m = number(argv[1],2048), k = number(argv[2],2048), n = number(argv[3],2048);
    unsigned calls = argc == 6 ? number(argv[5],64) : 1;
    unsigned workers = !strcmp(argv[4], "auto") ? mc_gemm_suggest_workers(m,k,n,calls)
                                                : number(argv[4],32);
    trial(m,k,n,workers,calls,0);
    return 0;
}
