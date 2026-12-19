// SPDX-License-Identifier: Apache-2.0
// Example of a PS application using libmorecore without a console, Python
// or an intermediate copy. Compare every output to the closed form.
#include <errno.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include "mc_platform.h"
#include "morecore.h"

static double now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC,&t);
    return t.tv_sec + t.tv_nsec*1e-9;
}

static unsigned number(const char *arg, unsigned limit)
{
    char *end;
    unsigned long value=strtoul(arg,&end,10);
    if (*end || !value || value>limit) {
        fprintf(stderr,"expected 1..%u, got %s\n",limit,arg);
        exit(2);
    }
    return value;
}

int main(int argc, char **argv)
{
    if (argc!=4) {
        fprintf(stderr,"usage: mccompute MIB HARTS ROUNDS\n");
        return 2;
    }
    unsigned mib=number(argv[1],MC_MAX_MIB-1), harts=number(argv[2],32);
    unsigned rounds=number(argv[3],4096), count=mib*MC_MIB/4;
    struct morecore *c;
    double t0=now();
    if (morecore_open_team(&c,mib*MC_MIB,harts)) { perror("morecore_open"); return 1; }
    double open_ms=(now()-t0)*1000;
    uint32_t *data=morecore_data(c);
    uint32_t m=1664525U, b=1013904223U, scale=1, bias=0;
    for (unsigned step=0;step<rounds;step++) {
        scale*=m;
        bias=bias*m+b;
    }
    printf("{\"mib\":%u,\"harts\":%u,\"rounds\":%u,\"open_ms\":%.3f,\"passes\":[",
           mib,harts,rounds,open_ms);
    for (unsigned pass=0; pass<2; pass++) {
        const uint32_t seed=pass ? 0x13579bdfU : 0;
        struct morecore_time out;
        double started=now();
        for (unsigned i=0;i<count;i++) data[i]=i^seed;
        double sent=now();
        if (morecore_affine(c,harts,rounds,m,b,&out)) {
            perror("morecore_affine");
            morecore_close(c);
            return 1;
        }
        double received=now();
        /* Keep successful verification vectorizable on Cortex-A9. Only
         * look up the first bad word when a mismatch was observed. */
        uint32_t diff=0;
        for (unsigned i=0;i<count;i++) diff |= data[i]^((i^seed)*scale+bias);
        if (diff) {
            unsigned i=0;
            while (i<count && data[i]==(i^seed)*scale+bias) ++i;
            fprintf(stderr,"result mismatch at pass %u word %u\n",pass,i);
            morecore_close(c);
            return 1;
        }
        double checked=now();
        printf("%s{\"checked\":%u,\"compute_ms\":%.3f,\"release_ms\":%.3f,"
               "\"arm_fill_ms\":%.3f,\"arm_verify_ms\":%.3f,"
               "\"wall_s\":%.6f,\"with_arm_s\":%.6f,\"million_updates_s\":%.3f}",
               pass ? "," : "",count,out.compute_ns/1e6,out.release_ns/1e6,
               (sent-started)*1000,(checked-received)*1000,
               received-sent,checked-started, (double)count*rounds*1000/out.compute_ns);
    }
    double start=now();
    if (morecore_close(c)) { perror("morecore_close"); return 1; }
    printf("],\"close_ms\":%.3f}\n",(now()-start)*1000);
    return 0;
}
