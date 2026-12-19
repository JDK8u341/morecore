// SPDX-License-Identifier: Apache-2.0
// Same PS packing, same PL microkernel, independent row-major reference.
#ifdef __riscv
#include <stdint.h>
#include "mc_platform.h"

int matrix_check(unsigned id)
{
    const struct mc_task *t = (void *)0x80800000;
    const uint32_t *base = (void *)0x81000000, *gold = (void *)0x82000000;
    unsigned n = t->multiplier;
    for (unsigned i = 4*id; i < n; i += 4*t->harts)
        for (unsigned j = 0; j < n; j += 4) {
            unsigned offset = mc_matrix_output(n, i, j);
            for (unsigned k = 0; k < 16; ++k)
                if (base[offset+k] != gold[(i+k/4)*n+j+k%4]) return 1;
        }
    return 0;
}
#else
#include "../board/platform/libmorecore.c"
#include <stdio.h>
#include <assert.h>
static void save(const char *name, const void *data, unsigned bytes)
{
    FILE *f = fopen(name, "wb");
    assert(f && fwrite(data, 1, bytes, f) == bytes && !fclose(f));
}
int main(int argc, char **argv)
{
    assert(argc == 3);
    unsigned n = atoi(argv[1]), harts = atoi(argv[2]);
    uint32_t size = morecore_matrix_bytes(n), seed = 7;
    assert(size && harts && harts <= 32);
    int pair = getenv("MC_DOT16") && !strcmp(getenv("MC_DOT16"), "1");
    struct mc_task task = { pair ? MC_TASK_MATMUL_DOT16 : MC_TASK_CUSTOM, size, harts, 1, n, 0 };
    int16_t *a = malloc(n*n*2), *b = malloc(n*n*2), *data = malloc(size);
    uint32_t *out = calloc(n*n, 4);
    assert(a && b && data && out);
    for (unsigned i = 0; i < n*n; ++i) {
        seed = seed * 1664525U + 1013904223U;
        a[i] = (int)(seed >> 16) - 32768;
        b[i] = (int)(seed & 65535) - 32768;
    }
    memset(data, 0xbd, size);
    pack_matrix(n,a,b,data,pair);
    for (unsigned i = 0; i < n; ++i)
        for (unsigned k = 0; k < n; ++k)
            for (unsigned j = 0; j < n; ++j)
                out[i*n+j] += (uint32_t)(a[i*n+k] * b[k*n+j]);
    save("task.bin", &task, sizeof(task));
    save("input.bin", data, size);
    save("output.bin", out, n*n*4);
    free(a);
    free(b);
    free(data);
    free(out);
    return 0;
}
#endif
