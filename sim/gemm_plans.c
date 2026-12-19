// SPDX-License-Identifier: Apache-2.0
// Exercise the public PL API without relying on aligned, zeroed operands.
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "mc_gemm.h"

static void check(int ok, const char *why)
{
    if (!ok) {
        fprintf(stderr, "GEMM plan failure: %s\n", why);
        exit(1);
    }
}

#ifdef MC_TEST_CREATE_FAILURE
static _Atomic int fail_at = -1;
extern int __real_pthread_create(pthread_t *, const pthread_attr_t *,
                                 void *(*)(void *), void *);
int __wrap_pthread_create(pthread_t *t, const pthread_attr_t *attr,
                          void *(*fn)(void *), void *arg)
{
    if (atomic_load(&fail_at) >= 0 && atomic_fetch_sub(&fail_at, 1) == 0) return EAGAIN;
    return __real_pthread_create(t, attr, fn, arg);
}
#endif

static uint32_t step(uint32_t *s)
{
    *s ^= *s << 13;
    *s ^= *s >> 17;
    *s ^= *s << 5;
    return *s;
}

static void run(unsigned m, unsigned k, unsigned n, unsigned workers, unsigned rounds)
{
    cpu_set_t before, after;
    check(!sched_getaffinity(0, sizeof before, &before), "read CPU mask");
    unsigned choice = mc_gemm_suggest_workers(m,k,n,rounds);
    check(choice && choice <= 32 && choice <= (unsigned)CPU_COUNT(&before), "bounded team");
    const unsigned left = m*k, right = k*n, size = m*n;
    int16_t *a = malloc((left+3)*sizeof(*a)), *b = malloc((right+5)*sizeof(*b));
    int16_t *aa = malloc(left*sizeof(*a)), *bb = malloc(right*sizeof(*b));
    uint32_t *c = malloc((size+3)*sizeof(*c)), *ref = malloc(size*sizeof(*ref));
    check(a && b && aa && bb && c && ref, "allocate buffers");
    struct mc_gemm *p = NULL;
    check(!mc_gemm_create(&p,m,k,n,workers) && p, "create");
    check(mc_gemm_run(p, NULL, b, c) == EINVAL && mc_gemm_run(p, a, NULL, c) == EINVAL &&
          mc_gemm_run(p, a, b, NULL) == EINVAL, "reject null buffers");
    uint32_t seed = 43+workers;
    for (unsigned round=0; round<rounds; ++round) {
        for (unsigned i=0; i<left; ++i) aa[i] = (int16_t)step(&seed);
        for (unsigned i=0; i<right; ++i) bb[i] = (int16_t)step(&seed);
        aa[0] = INT16_MIN;
        bb[0] = INT16_MIN;
        // Change both the address and the data between calls on one plan.
        // Neither packed inputs nor the previous output pointer are reusable.
        int16_t *ap = a + 1 + round%2, *bp = b + 3 - round%2;
        memcpy(ap,aa,left*sizeof(*a));
        memcpy(bp,bb,right*sizeof(*b));
        memset(c,0xa5,(size+3)*sizeof(*c));
        memset(ref,0,size*sizeof(*ref));
        for (unsigned i=0; i<m; ++i)
            for (unsigned x=0; x<k; ++x)
                for (unsigned j=0; j<n; ++j)
                    ref[i*n+j] += (uint32_t)(aa[i*k+x]*bb[x*n+j]);
        uint32_t *dst = c+1+round%2;
        check(!mc_gemm_run(p,ap,bp,dst), "run");
        check(!memcmp(dst,ref,size*sizeof(*ref)), "result or reuse");
        check(dst[-1] == 0xa5a5a5a5 && dst[size] == 0xa5a5a5a5, "output guard");
        check(!memcmp(ap,aa,left*sizeof(*a)) && !memcmp(bp,bb,right*sizeof(*b)), "inputs");
    }
    mc_gemm_destroy(p);
    check(!sched_getaffinity(0,sizeof after,&after) && CPU_EQUAL(&before,&after), "caller affinity");
    free(a); free(b); free(aa); free(bb); free(c); free(ref);
}

static void *peer(void *arg)
{
    unsigned n = *(unsigned *)arg;
    run(32,31,n,5,20);
    run(63,49,n+3,7,5);
    return NULL;
}

int main(void)
{
    struct mc_gemm *p = NULL;
    mc_gemm_destroy(NULL);
    check(!mc_gemm_suggest_workers(0,32,1,1) && !mc_gemm_suggest_workers(1,1,1,0) &&
          !mc_gemm_suggest_workers(2049,2048,2048,1) && mc_gemm_suggest_workers(1,1,1,1)==1,
          "invalid or tiny workload");
    unsigned large = mc_gemm_suggest_workers(2048,2048,2048,UINT32_MAX);
    check(large && large <= 32 && large == mc_gemm_suggest_workers(2048,2048,2048,64),
          "large workload");
    check(mc_gemm_create(&p,2049,1,1,1) == EINVAL && mc_gemm_create(&p,1,1,1,0) == EINVAL,
          "invalid plan dimensions");
    check(!mc_gemm_create(&p,16,16,16,8), "create unused plan");
    mc_gemm_destroy(p);
#ifdef MC_TEST_CREATE_FAILURE
    for (int i=0; i<7; ++i) {
        atomic_store(&fail_at,i);
        p = NULL;
        int rc = mc_gemm_create(&p,32,1,32,8);
        if (!rc) {
            int16_t a[32]={0}, b[32]={0};
            uint32_t c[32*32];
            rc = mc_gemm_run(p,a,b,c);
        }
        mc_gemm_destroy(p);
        check(rc==EAGAIN, "partial initialization cleanup");
    }
    atomic_store(&fail_at,-1);
#endif
    run(1,1,1,1,7);
    run(1,2048,5,3,4);
    run(2048,1,1,3,4);
    run(1,2,2048,32,3);
    run(96,17,96,6,6);
    run(64,513,31,9,3);
    run(95,65,191,13,4);
    run(160,63,160,26,4);
    run(224,51,224,26,3);
    run(128,81,192,16,3);
    run(128,65,144,17,4);
    // Full waves followed by different numbers of participants. Exercise
    // the depth barrier at 512 products and writeback of a partial column.
    run(32,1025,97,3,5);
    run(96,513,135,6,5);
    run(96,33,129,13,20);
    run(160,15,161,26,6);
    run(64,19,513,32,4);
    run(416,17,416,26,3);
    run(512,7,512,26,3);
    unsigned sizes[2]={33,69};
    pthread_t tid;
    check(!pthread_create(&tid,NULL,peer,&sizes[0]), "start peer");
    peer(&sizes[1]);
    check(!pthread_join(tid,NULL), "join peer");
    puts("GEMM plans PASS independent callers, affinity, guards, tails, reuse");
    return 0;
}
