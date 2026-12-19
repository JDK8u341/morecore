/* SPDX-License-Identifier: Apache-2.0
 * Build the kernels and caller separately to check ABI compatibility. */
#include <stdint.h>
#include <limits.h>
#ifdef __cplusplus
extern "C" {
#endif
uint32_t pair_u(uint32_t, uint32_t, uint32_t *);
int32_t pair_s(int32_t, int32_t, int32_t *);
uint32_t twice(uint32_t);
uint32_t product_high(uint32_t, uint32_t);
uint32_t mix(uint32_t, uint32_t);
double fp_abi(float, double);
uint32_t increment(uint32_t *);

#ifndef MC_CALLER
uint32_t pair_u(uint32_t a, uint32_t b, uint32_t *r) {
    *r = a % b;
    return a / b;
}
int32_t pair_s(int32_t a, int32_t b, int32_t *r) {
    *r = a % b;
    return a / b;
}
uint32_t twice(uint32_t x) { return x << 1; }
uint32_t product_high(uint32_t x, uint32_t y) { return (uint64_t)x*y >> 32; }
uint32_t mix(uint32_t a, uint32_t b) {
    return ((a << (b & 31)) ^ (b >> (a & 31))) + a*b;
}
double fp_abi(float a, double b) { return a*b + 1.0; }
uint32_t increment(uint32_t *x) { return __atomic_fetch_add(x, 1, __ATOMIC_SEQ_CST); }
#endif
#ifdef __cplusplus
}
#endif

#ifdef MC_CALLER
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>

static uint32_t count;
static void *worker(void *arg) {
    for (unsigned i=0; i<128; ++i) increment(&count);
    return arg;
}
static void verify(uint32_t a, uint32_t b) {
    uint32_t rem;
    if (twice(a) != a+a || product_high(a,b) != (uint64_t)a*b >> 32 ||
        mix(a,b) != (((a << (b & 31)) ^ (b >> (a & 31))) + a*b)) abort();
    if (!b) return; /* Keep the C reference defined. */
    uint32_t q = pair_u(a,b,&rem);
    if (rem >= b || (uint64_t)q*b + rem != a) abort();
    int32_t x = (int32_t)a, y = (int32_t)b, r;
    if (x == INT32_MIN && y == -1) return;
    int32_t z = pair_s(x,y,&r);
    if ((int64_t)z*y + r != x || llabs(r) >= llabs(y) ||
        (r != 0 && (r < 0) != (x < 0))) abort();
}
int main(void) {
    static const uint32_t edge[] = {0,1,2,3,7,31,32,63,511,65535,65536,
        INT32_MAX,0x80000000u,0x80000001u,0xfffffffeu,UINT32_MAX};
    for (unsigned i=0; i<16; ++i)
        for (unsigned j=0; j<16; ++j) verify(edge[i],edge[j]);
    uint32_t x = 711;
    for (unsigned i=0; i<8192; ++i) {
        x = x*1664525u+1013904223u;
        verify(x, (i&1) ? i : (x ^ (x>>13) ^ 0x7fffffffu));
    }
    if (fp_abi(1.5f,-3.0) != -3.5) abort();
    pthread_t t;
    if (pthread_create(&t,NULL,worker,NULL)) abort();
    worker(NULL);
    if (pthread_join(t,NULL) || count != 256) abort();
    puts("ABI PASS 8448 pairs, shifts, MULH, floating point, threads and atomics");
    return 0;
}
#endif
