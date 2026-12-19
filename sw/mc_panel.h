// SPDX-License-Identifier: Apache-2.0
#ifndef MORECORE_PANEL_H
#define MORECORE_PANEL_H
#include <stdint.h>

/* Pair selection is a compile-time constant at the call sites. The
 * inner loop uses the same register allocation for both instructions. */
#define LOAD(reg,off,src) ".if %5\nlw " #reg "," #off "*2(%" #src ")\n" \
                          ".else\nlh " #reg "," #off "(%" #src ")\n.endif\n"
#define PRODUCT(reg,x,y) ".if %5\n.insn r 0x0b,0,0," #reg "," #x "," #y "\n" \
                         ".else\nmul " #reg "," #x "," #y "\n.endif\n"
static inline __attribute__((always_inline)) void panel(const int16_t *a, const int16_t *b,
                                                       uint32_t *c, unsigned n, int clear,
                                                       int pair)
{
#if defined(__riscv_mul) && __riscv_xlen == 32 && defined(__OPTIMIZE__) && !defined(MC_PORTABLE_MATRIX)
    /* 16 accumulators and four B values stay in integer registers.
     * Three independent products hide the two-cycle load/mul hazard
     * on MoreCore. n is always nonzero, A/B point to n groups of four.
     * The compiler saves the clobbered registers once per outer tile.
     * clear is a compile-time immediate; small jobs never load stale C. */
    const int16_t *end = a + 4*n;
    __asm__ volatile(
        ".if %4\n"
        "li s0,0\n"
        "li s1,0\n"
        "li s2,0\n"
        "li s3,0\n"
        "li s4,0\n"
        "li s5,0\n"
        "li s6,0\n"
        "li s7,0\n"
        "li s8,0\n"
        "li s9,0\n"
        "li s10,0\n"
        "li s11,0\n"
        "li a4,0\n"
        "li a5,0\n"
        "li a6,0\n"
        "li a7,0\n"
        ".else\n"
        "lw s0,0(%2)\n"
        "lw s1,4(%2)\n"
        "lw s2,8(%2)\n"
        "lw s3,12(%2)\n"
        "lw s4,16(%2)\n"
        "lw s5,20(%2)\n"
        "lw s6,24(%2)\n"
        "lw s7,28(%2)\n"
        "lw s8,32(%2)\n"
        "lw s9,36(%2)\n"
        "lw s10,40(%2)\n"
        "lw s11,44(%2)\n"
        "lw a4,48(%2)\n"
        "lw a5,52(%2)\n"
        "lw a6,56(%2)\n"
        "lw a7,60(%2)\n"
        ".endif\n"
        "1:\n"
        LOAD(t4,0,0)
        LOAD(t0,0,1)
        LOAD(t1,2,1)
        LOAD(t2,4,1)
        LOAD(t3,6,1)
        PRODUCT(t5,t4,t0)
        PRODUCT(t6,t4,t1)
        PRODUCT(ra,t4,t2)
        "add s0,s0,t5\n"
        PRODUCT(t5,t4,t3)
        LOAD(t4,2,0)
        "add s1,s1,t6\n"
        "add s2,s2,ra\n"
        "add s3,s3,t5\n"
        PRODUCT(t5,t4,t0)
        PRODUCT(t6,t4,t1)
        PRODUCT(ra,t4,t2)
        "add s4,s4,t5\n"
        PRODUCT(t5,t4,t3)
        LOAD(t4,4,0)
        "add s5,s5,t6\n"
        "add s6,s6,ra\n"
        "add s7,s7,t5\n"
        PRODUCT(t5,t4,t0)
        PRODUCT(t6,t4,t1)
        PRODUCT(ra,t4,t2)
        "add s8,s8,t5\n"
        PRODUCT(t5,t4,t3)
        LOAD(t4,6,0)
        "add s9,s9,t6\n"
        "add s10,s10,ra\n"
        "add s11,s11,t5\n"
        PRODUCT(t5,t4,t0)
        PRODUCT(t6,t4,t1)
        PRODUCT(ra,t4,t2)
        "add a4,a4,t5\n"
        PRODUCT(t5,t4,t3)
        "addi %0,%0,8*(1+%5)\n"
        "add a5,a5,t6\n"
        "add a6,a6,ra\n"
        "add a7,a7,t5\n"
        "addi %1,%1,8*(1+%5)\n"
        "bne %0,%3,1b\n"
        "sw s0,0(%2)\n"
        "sw s1,4(%2)\n"
        "sw s2,8(%2)\n"
        "sw s3,12(%2)\n"
        "sw s4,16(%2)\n"
        "sw s5,20(%2)\n"
        "sw s6,24(%2)\n"
        "sw s7,28(%2)\n"
        "sw s8,32(%2)\n"
        "sw s9,36(%2)\n"
        "sw s10,40(%2)\n"
        "sw s11,44(%2)\n"
        "sw a4,48(%2)\n"
        "sw a5,52(%2)\n"
        "sw a6,56(%2)\n"
        "sw a7,60(%2)\n"
        : "+&r"(a), "+&r"(b) : "r"(c), "r"(end), "i"(clear), "i"(pair)
        : "s0", "s1", "s2", "s3", "s4", "s5", "s6", "s7", "s8", "s9", "s10", "s11",
          "a4", "a5", "a6", "a7", "t0", "t1", "t2", "t3", "t4", "t5", "t6", "ra", "memory");
#else
    uint32_t v[16];
    for (int i = 0; i < 16; ++i) v[i] = clear ? 0 : c[i];
    for (unsigned k = 0; k < n; ++k) {
        unsigned pos = pair ? 8*(k/2) + k%2 : 4*k;
        unsigned stride = pair ? 2 : 1;
        for (int i = 0; i < 4; ++i)
            for (int j = 0; j < 4; ++j)
                v[4*i+j] += (uint32_t)(a[pos+i*stride] * b[pos+j*stride]);
    }
    for (int i = 0; i < 16; ++i) c[i] = v[i];
#endif
}

#undef LOAD
#undef PRODUCT

#endif
