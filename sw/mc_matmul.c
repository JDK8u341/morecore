// SPDX-License-Identifier: Apache-2.0
// Sample custom kernels 256, 257 and 258. Multiply two packed n x n signed 16-bit
// matrices. C holds the low 32 bits of each sum in 4 x 4 tiles.
// Each worker writes whole, disjoint 64-byte cache lines.
#include <errno.h>
#include <stddef.h>
#include <stdint.h>
#include <stdatomic.h>
#include "mc_platform.h"

/* The PS sends paired panels only after OPEN has advertised support.
 * Probe once before there are any worker threads. QEMU, old bitstreams
 * and non-MoreCore systems stay on ordinary RV32IM instructions. */
#ifdef MC_BARE_MATRIX
static const unsigned dot16 = 1;
#else
static unsigned dot16;

unsigned mc_kernel_init(unsigned features)
{
    dot16 = !!(features & MC_F_DOT16);
#if defined(__riscv) && !defined(MC_PORTABLE_MATRIX)
    if (dot16) {
        uint32_t x = 0x80000005U, y = 0x0003fff9U, v;
        __asm__ volatile(".insn r 0x0b,0,0,%0,%1,%2" : "=r"(v) : "r"(x), "r"(y));
        dot16 = v == (uint32_t)(-32768*3 - 5*7);
    }
#endif
    return dot16 ? MC_KERNEL_DOT16 : 0;
}
#endif

#include "mc_panel.h"

enum { SIDE = 8, GROUP = 4 };

/* The dispatcher serializes jobs. A wave contains one output tile per
 * participant. Only the final wave may use fewer participants. A hart
 * cannot enter the next job until the dispatcher has joined this one.
 * Keep the read-mostly generation away from the arrival counter. */
static _Alignas(64) _Atomic uint32_t arrivals;
static _Alignas(64) _Atomic uint32_t generation;

static void meet(unsigned count)
{
    uint32_t old = atomic_load_explicit(&generation, memory_order_relaxed);
    if (atomic_fetch_add_explicit(&arrivals, 1, memory_order_acq_rel) + 1 == count) {
        atomic_store_explicit(&arrivals, 0, memory_order_relaxed);
        atomic_store_explicit(&generation, old+1, memory_order_release);
    } else {
        while (atomic_load_explicit(&generation, memory_order_relaxed) == old) {}
        atomic_thread_fence(memory_order_acquire);
    }
}

/* Keep the two 2 KiB output halves in the same 32 sets, one per way.
 * Inputs occupy the other half of the private 8 KiB D-cache. Every
 * participant follows the same K schedule, including at the edges. */
static void large_tile(void *data, unsigned n, unsigned i, unsigned j, unsigned count, int pair)
{
    unsigned width = MC_MATRIX_WIDTH(n);
    const int16_t *in = data;
    uint32_t *c = (uint32_t *)data + mc_matrix_output(n, 32*i, 32*j);
    unsigned rows = n/4 - i*SIDE, cols = n/4 - j*SIDE;
    if (rows > SIDE) rows = SIDE;
    if (cols > SIDE) cols = SIDE;
    unsigned ai = i, bj = j;
    for (unsigned x = 0; x < 512; ++x) {
        c[x] = 0;
        c[1024+x] = 0;
    }
    for (unsigned k = 0; k < n; k += 16) {
        /* Prevent fast workers from displacing input panels before
         * their peers can reuse them. Synchronize after zeroing the
         * private outputs, then only once per 256 or 512 K elements. */
        if (count >= 8 && k % (count > 16 ? 256 : 512) == 0)
            meet(count);
        unsigned len = n-k < 16 ? n-k : 16;
        const int16_t *left = in + (k/16*width + ai)*2048;
        const int16_t *right = in + (k/16*width + bj)*2048 + 1536;
        if (++ai == width) ai = 0;
        if (++bj == width) bj = 0;
        for (unsigned r = 0; r < rows; ++r)
            for (unsigned s = 0; s < cols; ++s) {
                uint32_t *dst = c + (r/4)*1024 + ((r%4)*SIDE+s)*16;
                if (pair) panel(left + r*64, right + s*64, dst, len, 0, 1);
                else panel(left + r*64, right + s*64, dst, len, 0, 0);
            }
    }
}

/* With a short K dimension each 4x4 result can stay in registers
 * from zero to the final store. Assign rectangular regions, so adding
 * workers does not require every core to stream all columns of B. */
static void small_matrix(void *data, unsigned n, unsigned harts, unsigned id, int pair)
{
    const int16_t *a = data, *b = a + n*n;
    uint32_t *c = (uint32_t *)data + n*n;
    unsigned blocks = n/4;
    /* For four-row input panels of at least 1 KiB, a fourth band
     * would send another complete column stream through the L2 port. */
    unsigned bands = harts <= 2 ? harts : harts <= 6 ? 2 :
                     harts <= 10 || n >= 128 ? 3 : 4;
    unsigned band = id*bands/harts;
    unsigned first = (band*harts+bands-1)/bands;
    unsigned last = ((band+1)*harts+bands-1)/bands;
    unsigned row0 = blocks*first/harts, row1 = blocks*last/harts;
    unsigned col0 = blocks*(id-first)/(last-first);
    unsigned col1 = blocks*(id-first+1)/(last-first);
    for (unsigned j0 = col0; j0 < col1; j0 += 4) {
        unsigned end = j0+4 < col1 ? j0+4 : col1;
        for (unsigned i = row0; i < row1; ++i)
            for (unsigned j = j0; j < end; ++j) {
                uint32_t *dst = c+(i*blocks+j)*16;
                if (pair) panel(a+4*i*n, b+4*j*n, dst, n, 1, 1);
                else panel(a+4*i*n, b+4*j*n, dst, n, 1, 0);
            }
    }
}

int mc_kernel(const struct mc_task *t, void *data, unsigned id)
{
    unsigned n = t->multiplier, count = t->rounds, h = t->harts;
    int pair = t->op == MC_TASK_MATMUL_DOT16;
    if (pair ? !dot16 : t->op != MC_TASK_CUSTOM && t->op != MC_TASK_MATMUL_BATCH)
        return EOPNOTSUPP;
    if ((!pair && (t->op == MC_TASK_CUSTOM) != (count == 1)) || t->addend ||
        !t->bytes || t->bytes != mc_matrix_batch_bytes(n, count) ||
        !h || h > 32 || id >= h) return EINVAL;
    unsigned stride = mc_matrix_bytes(n);
    unsigned char *base = data;
    if (MC_MATRIX_TILED(n)) {
        unsigned width = MC_MATRIX_WIDTH(n), tiles = width*width;
        /* Run ONE sequence of waves across the entire batch. Otherwise
         * a non-participant in a short wave could enter the next matrix
         * while its peers were still waiting at the previous barrier. */
        unsigned total = count*tiles;
        for (unsigned q = id; q < total; q += h) {
            unsigned job = count == 1 ? 0 : q/tiles;
            unsigned tile = q - job*tiles;
            unsigned first = tile / (GROUP*width) * GROUP;
            unsigned height = width-first < GROUP ? width-first : GROUP;
            unsigned within = tile % (GROUP*width);
            unsigned active = total - (q-id);
            large_tile(base + job*stride, n, first + within%height, within/height,
                       active < h ? active : h, pair);
        }
    } else {
        /* Split independent small jobs only when the combined footprint
         * fits in L2. Bound the groups by the live jobs and the requested
         * workers. A group of one can keep a 32x32 product in L1. */
        unsigned groups = 1;
        if (count > 1 && stride <= 65536) {
            unsigned fit = 131072/stride;
            groups = count < fit ? count : fit;
            if (groups > h) groups = h;
            if (groups > 2 && count%groups && count%(groups-1) == 0)
                --groups;
        }
        unsigned first = 0, last = h, group = 0;
        if (groups > 1) {
            group = id*groups/h;
            first = (group*h+groups-1)/groups;
            last = ((group+1)*h+groups-1)/groups;
        }
        for (unsigned j = group; j < count; j += groups)
            small_matrix(base + j*stride, n, last-first, id-first, pair);
    }
    return 0;
}
