// SPDX-License-Identifier: Apache-2.0
// Verify all output owners and exercise the parallel wave barrier.
#include <pthread.h>
#include <string.h>
#include <assert.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include "mc_platform.h"
#ifdef NDEBUG
#error "These tests require assertions"
#endif

int mc_kernel(const struct mc_task *, void *, unsigned);
unsigned mc_kernel_init(unsigned);

static int16_t input(unsigned n, unsigned i, unsigned j)
{
    return (int16_t)((i*n+j) * 0x9e3779b1U + 0x941f43cbU);
}

/* Each participant gets a distinct copy including poisoned outputs.
 * Meet concurrently just as on the board. Overlapping writers can no
 * longer conceal each other by storing the same value. */
struct execution {
    struct mc_task *task;
    uint32_t *data;
    unsigned id;
};

static void *execute(void *arg)
{
    struct execution *job = arg;
    assert(!mc_kernel(job->task, job->data, job->id));
    return NULL;
}

static void run_test(unsigned n, unsigned h, unsigned count, int pair)
{
    unsigned width = (n+31)/32;
    unsigned stride = mc_matrix_bytes(n);
    struct mc_task t = { count == 1 ? MC_TASK_CUSTOM : MC_TASK_MATMUL_BATCH,
                         mc_matrix_batch_bytes(n, count), h, count, n, 0 };
    if (pair) t.op = MC_TASK_MATMUL_DOT16;
    assert(t.bytes == count*(n > 160 ? 8192*width*width : 8*n*n));
    int16_t *input_data = malloc(t.bytes);
    unsigned char *seen = calloc(count*n*n, 1);
    assert(input_data && seen);
    const uint32_t poison = 0x5b5b5b5b;
    memset(input_data, 0x5b, t.bytes);
    unsigned step = MC_MATRIX_K(n);
    for (unsigned job = 0; job < count; ++job) {
        int16_t *a = input_data+job*(stride/2), *b = a+n*n;
        for (unsigned k0 = 0; k0 < n; k0 += step) {
            unsigned len = n-k0 < step ? n-k0 : step;
            for (unsigned i = 0; i < n; i += 4)
                for (unsigned k = 0; k < len; k++)
                    for (unsigned x = 0; x < 4; x++) {
                        unsigned lane = pair ? 8*(k/2)+2*x+k%2 : 4*k+x;
                        unsigned index = k0*n + i*len + lane;
                        if (n > 160) {
                            unsigned z = k0/16, page = z*width + (i/32+z)%width;
                            unsigned offset = page*2048 + i%32*16 + lane;
                            a[offset] = input(n, job*n+i+x, k0+k);
                            a[offset + 1536] = k0+k == i+x;
                        } else {
                            a[index] = input(n, job*n+i+x, k0+k);
                            b[index] = k0+k == i+x;
                        }
                    }
        }
    }
    struct execution jobs[32];
    pthread_t threads[32];
    for (unsigned id = 0; id < h; ++id) {
        jobs[id] = (struct execution){ &t, malloc(t.bytes), id };
        assert(jobs[id].data);
        memcpy(jobs[id].data, input_data, t.bytes);
    }
    for (unsigned id = 0; id < h; ++id)
        assert(!pthread_create(&threads[id], NULL, execute, &jobs[id]));
    for (unsigned id = 0; id < h; ++id) {
        assert(!pthread_join(threads[id], NULL));
        for (unsigned job = 0; job < count; ++job) {
            uint32_t *data = jobs[id].data+job*(stride/4);
            int16_t *a = input_data+job*(stride/2);
            if (n > 160) {
                for (unsigned p = 0; p < 2*width*width; ++p) {
                    assert(!memcmp(a+p*2048, data+p*1024, 1024));
                    assert(!memcmp(a+p*2048+1536, data+p*1024+768, 1024));
                }
            } else {
                assert(!memcmp(a, data, n*n*4));
            }
            for (unsigned i = 0; i < n; i += 4)
                for (unsigned j = 0; j < n; j += 4) {
                    unsigned base = mc_matrix_output(n, i, j);
                    assert(!(base%16) && base+16 <= stride/4);
                    for (unsigned k = 0; k < 16; ++k) {
                        uint32_t word = data[base+k];
                        if (word == poison) continue;
                        unsigned row = job*n+i+k/4, col = j+k%4;
                        unsigned q = row*n+col;
                        assert(!seen[q] && word == (uint32_t)input(n, row, col));
                        seen[q] = 1;
                    }
                }
        }
        free(jobs[id].data);
    }
    for (unsigned q = 0; q < n*n*count; ++q) assert(seen[q]);
    assert(mc_kernel(&t, input_data, h) == EINVAL);
    unsigned original = t.op;
    t.op = count == 1 ? MC_TASK_MATMUL_BATCH : MC_TASK_CUSTOM;
    assert(mc_kernel(&t, input_data, 0) == EINVAL);
    t.op = original;
    t.bytes -= 4;
    assert(mc_kernel(&t, input_data, 0) == EINVAL);
    t.rounds = UINT32_MAX;
    t.bytes = 0;
    assert(mc_kernel(&t, input_data, 0) == EINVAL);
    free(input_data);
    free(seen);
}

static void run(unsigned n, unsigned h, unsigned count)
{
    run_test(n, h, count, 0);
    if (n <= 320 || (h == 26 && n == 512)) run_test(n, h, count, 1);
}

int main(void)
{
    struct mc_task t = { MC_TASK_MATMUL_DOT16, 128, 1, 1, 4, 0 };
    assert(!mc_kernel_init(0));
    assert(mc_kernel(&t, NULL, 0) == EOPNOTSUPP);
    assert(mc_kernel_init(MC_F_DOT16) == MC_KERNEL_DOT16);
    const unsigned cases[][2] = {
        {4, 26}, {8, 3}, {12, 31}, {28, 1}, {80, 5}, {104, 8}, {104, 13}, {104, 26}, {128, 4}, {132, 4}, {160, 1}, {164, 1}, {164, 26}, {180, 32}, {192, 7}, {208, 26}, {252, 13},
        {256, 8}, {256, 13}, {320, 32}, {416, 4}, {260, 26}, {316, 17}, {416, 13},
        {416, 26}, {448, 7}, {512, 26}, {540, 8}, {548, 26}, {516, 32}, {640, 13}, {1024, 26}
    };
    for (unsigned i = 0; i < sizeof(cases)/sizeof(cases[0]); ++i)
        run(cases[i][0], cases[i][1], 1);
    run(4, 26, 4096);
    run(28, 13, 14);
    run(32, 26, 25);
    run(52, 26, 13);
    run(64, 13, 12);
    run(72, 26, 8);
    run(104, 26, 8);
    run(164, 26, 3);
    run(208, 13, 3);
    run(260, 26, 4);
    run(288, 8, 2);
    puts("Matrix PASS: scalar/DOT16, rectangular and cyclic partitions, signed values, partial batches and unique writers");
}
