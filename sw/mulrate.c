// Eight interleaved chains measure issue throughput rather than latency.
#include "dhry/port.h"
#include "mul_expected.h"
int errors;
extern void mul_loop(uint32_t *, unsigned);

int mulrate(unsigned id) {
    uint32_t v[8];
    for(unsigned i=0;i<8;i++) v[i]=0x41acbe01u+id*16+i*2;
    uint64_t start=bench_begin();
    mul_loop(v,RUNS);
    uint64_t end=bench_end();
    for(unsigned i=0;i<8;i++) errors|=v[i]!=mul_expected[id][i];
    return bench_result(start,end);
}
