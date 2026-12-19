// SPDX-License-Identifier: Apache-2.0
// Host half of sw/mc_matmul.c. Verify against a row-major ARM reference.
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "morecore.h"

static double now(void)
{
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) { perror("clock"); exit(1); }
    return t.tv_sec + 1e-9*t.tv_nsec;
}

static unsigned number(const char *arg, unsigned limit)
{
    char *end;
    unsigned long n = strtoul(arg, &end, 10);
    return (*end || n > limit) ? 0 : n;
}

static void reference(unsigned n, const int16_t *restrict a, const int16_t *restrict b,
                      uint32_t *restrict c)
{
    for (unsigned i = 0; i < n; ++i)
        for (unsigned k = 0; k < n; ++k)
            for (unsigned j = 0; j < n; ++j)
                c[i*n+j] += (uint32_t)(a[i*n+k] * b[k*n+j]);
}

int main(int argc, char **argv)
{
    unsigned n = argc >= 3 ? number(argv[1], 1024) : 0;
    unsigned h = argc >= 3 ? number(argv[2], 32) : 0;
    int detailed = argc >= 4;
    int sleep = detailed && !strcmp(argv[3], "sleep");
    unsigned jobs = argc == 5 ? number(argv[4], 4096) : 1;
    unsigned bytes = morecore_matrix_batch_bytes(n, jobs);
    if (!bytes || !h || argc > 5 || (detailed && !sleep && strcmp(argv[3], "team"))) {
        fputs("usage: mcmatrix N HARTS [team|sleep [COUNT]] (N multiple of 4, 4..1024)\n", stderr);
        return 2;
    }
    unsigned cells = n*n, count = jobs*cells;
    int16_t *a = malloc(count*2), *b = malloc(count*2);
    uint32_t *gold = calloc(count, 4), *out = malloc(count*4);
    if (!a || !b || !gold || !out) { perror("matrices"); return 1; }
    uint32_t seed = 7;
    for (unsigned i = 0; i < count; ++i) {
        seed = seed*1664525U + 1013904223U;
        a[i] = (int)(seed >> 16) - 32768;
        b[i] = (int)(seed & 65535) - 32768;
    }
    double start = now();
    for (unsigned j = 0; j < jobs; ++j)
        reference(n, a+j*cells, b+j*cells, gold+j*cells);
    double ref = now()-start;
    struct morecore *c;
    start = now();
    if (morecore_open_team(&c, bytes, sleep ? 0 : h)) {
        perror("morecore_open_team"); return 1;
    }
    double opened = now()-start, service = 0, unpack = 0;
    const char *backend = morecore_matrix_dot16(c) ? "dot16" : "rv32m";
    int rc = 1;
    for (int pass = 1; pass <= 2; ++pass) {
        struct morecore_matrix_time t;
        /* Change every row on the second submission. A stale DMA result
         * cannot pass even though we only need a single ARM reference. */
        if (pass == 2)
            for (unsigned j = 0; j < jobs; ++j)
                for (unsigned i = j*cells; i < j*cells+cells/2; ++i) {
                    int16_t first = a[i];
                    a[i] = a[i+cells/2];
                    a[i+cells/2] = first;
                }
        if (morecore_matmul_batch(c, h, n, jobs, a, b, out, &t)) {
            perror("morecore_matmul_batch");
            goto out;
        }
        service += (t.pack_ns+t.dispatch_ns+t.unpack_ns)*1e-9;
        unpack += t.unpack_ns*1e-9;
        for (unsigned j = 0; j < jobs; ++j)
            for (unsigned i = 0; i < cells; ++i)
                if (out[j*cells+i] != gold[j*cells+(pass == 1 ? i : (i+cells/2)%cells)]) {
                    fprintf(stderr, "mismatch in job %u at (%u,%u)\n", j, i/n, i%n);
                    goto out;
                }
        printf("MATMUL PASS n=%u harts=%u pass=%d checked=%u compute_ms=%.3f release_ms=%.3f "
               "dispatch_ms=%.3f with_pack_ms=%.3f arm_reference_ms=%.3f million_mac_s=%.3f\n",
               n, h, pass, count, t.pl.compute_ns/1e6, t.pl.release_ns/1e6,
               t.dispatch_ns/1e6, (t.pack_ns+t.dispatch_ns)/1e6, ref*1e3,
               1e3*count*n/t.pl.compute_ns);
    }
    rc = 0;
out:
    start = now();
    if (morecore_close(c)) { perror("morecore_close"); rc = 1; }
    double closed = now()-start;
    if (jobs > 1 && !rc)
        printf("BATCH PASS jobs=%u ms_per_matrix=%.6f\n", jobs, (opened+service+closed)*500/jobs);
    if (detailed && !rc)
        printf("SESSION PASS mode=%s backend=%s open_ms=%.3f close_ms=%.3f unpack_ms=%.3f total_ms=%.3f\n",
               argv[3], backend, opened*1e3, closed*1e3, unpack*1e3, (opened+service+closed)*1e3);
    free(a);
    free(b);
    free(gold);
    free(out);
    return rc;
}
