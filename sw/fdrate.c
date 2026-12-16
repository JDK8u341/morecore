// SPDX-License-Identifier: Apache-2.0
// One shared PL FPU. All harts participate in the wall-clock interval.
#include "dhry/port.h"

int errors;
extern int fd_loop(unsigned id, unsigned iterations);

int fdrate(unsigned id) {
    __asm__ volatile ("csrs sstatus,%0\nfscsr zero" :: "r"(0x6000) : "memory");
    uint64_t begin=bench_begin();
    errors=fd_loop(id,RUNS);
    uint64_t end=bench_end();
    return bench_result(begin,end);
}
