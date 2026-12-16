// SPDX-License-Identifier: Apache-2.0
// Compare all four RV32M division operations with widened host arithmetic.
#include "Vmc_div.h"
#include <cstdint>
#include <cstdio>
#include <cstdlib>

static Vmc_div d;
static uint64_t cases, cycles;
static uint32_t seed=0xa859eb31;

static uint32_t next_word() {
    seed^=seed<<13;
    seed^=seed>>17;
    seed^=seed<<5;
    return seed;
}

static void step() {
    d.clk=0; d.eval();
    d.clk=1; d.eval();
}

static void run(uint32_t a,uint32_t b,unsigned op) {
    int64_t x=(op&1) ? int64_t(a) : int64_t(int32_t(a));
    int64_t y=(op&1) ? int64_t(b) : int64_t(int32_t(b));
    uint32_t ref=y ? uint32_t(op&2 ? x%y : x/y) : (op&2 ? a : UINT32_MAX);
    d.upper=(cases^(cases>>2)^(cases>>6))&1;
    d.a=d.upper ? ~a : a; d.b=d.upper ? ~b : b;
    d.a_hi=d.upper ? a : ~a; d.b_hi=d.upper ? b : ~b;
    d.op=op; d.start=1; step();
    d.start=0;
    // The caller may immediately reuse the input operands.
    d.upper^=1; d.a_hi=~a; d.b_hi=~b; d.a=~a; d.b=~b; d.op=op^3;
    unsigned wait=0;
    while(!d.done && wait<36) { step(); ++wait; }
    if(!d.done || d.result!=ref || !wait) {
        fprintf(stderr,"DIV op=%u a=%08x b=%08x got=%08x expected=%08x wait=%u\n",
                op,a,b,d.result,ref,wait);
        std::exit(1);
    }
    ++cases; cycles+=wait+1;
}

int main(int argc,char **argv) {
    Verilated::commandArgs(argc,argv);
    d.reset=1; d.start=0; step(); d.reset=0;
    for(int a=-128;a<128;++a)
        for(int b=-128;b<128;++b)
            for(unsigned op=0;op<4;++op) run(a,b,op);
    // Cover all operand widths around quotient changes and signed overflow.
    for(unsigned k=0;k<32;++k) {
        uint32_t base=uint32_t(1)<<k;
        for(int offset=-2;offset<=2;++offset) {
            uint32_t b=base+offset;
            for(int m=-4;m<=4;++m)
                for(int delta=-2;delta<=2;++delta)
                    for(unsigned op=0;op<4;++op) run(b*m+delta,b,op);
        }
    }
    for(unsigned i=0;i<250000;++i) {
        uint32_t a=next_word(), b=next_word()>>(i%32);
        if(i&1) b=0u-b;
        for(unsigned op=0;op<4;++op) run(a,b,op);
    }
    d.final();
    printf("DIV reference PASS %llu operations in %llu cycles\n",
           (unsigned long long)cases,(unsigned long long)cycles);
}
