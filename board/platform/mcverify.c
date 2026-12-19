// SPDX-License-Identifier: Apache-2.0
// Native API qualification. Run with the PL service and >= 1 MiB free.
#include <errno.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>
#include "morecore.h"

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr,"mcverify:%d: %s (errno %d)\n",__LINE__,#x,errno); exit(1); \
} } while (0)

static void integers(unsigned h)
{
    struct morecore *c,*other;
    enum { N=8195 };
    CHECK(morecore_open_team(&c,4096,33)<0 && errno==EINVAL && !c);
    CHECK(morecore_open(&c,0)<0 && errno==EINVAL && !c);
    CHECK(morecore_open(&c,3)<0 && errno==EINVAL && !c);
    CHECK(!morecore_open(&c,4*N));
    CHECK(morecore_open(&other,4096)<0 && (errno==EAGAIN || errno==EACCES) && !other);
    CHECK(morecore_affine(c,0,1,1,1,NULL)<0 && errno==EINVAL);
    CHECK(morecore_saxpy(c,h,1,1.0f,NULL)<0 && errno==EINVAL);
    CHECK(morecore_custom(c,2,h,1,0,0,NULL)<0 && errno==EINVAL);
    pid_t child=fork();
    CHECK(child>=0);
    if (!child)
        _exit(morecore_data(c)==NULL && morecore_close(c)<0 && errno==EPERM ? 0 : 1);
    int status;
    CHECK(waitpid(child,&status,0)==child && WIFEXITED(status) && WEXITSTATUS(status)==0);
    uint32_t *a=morecore_data(c);
    CHECK(a);
    for (unsigned i=0;i<N;i++) { CHECK(!a[i]); a[i]=i; }
    CHECK(!morecore_affine(c,h,1,7,13,NULL));
    CHECK(!morecore_affine(c,1,1,3,5,NULL));
    for (unsigned i=0;i<N;i++) CHECK(a[i]==(i*7+13)*3+5);
    CHECK(!morecore_close(c));
}

static void alternating(unsigned h)
{
    struct morecore *c;
    enum { N=1024, REP=5 };
    // An abandoned session must be reclaimed and zeroed on the next OPEN.
    pid_t child=fork();
    CHECK(child>=0);
    if (!child) {
        if (morecore_open_team(&c,4*N,h)) _exit(1);
        ((volatile uint32_t *)morecore_data(c))[0]=0x81ce42;
        _exit(0);
    }
    int status;
    CHECK(waitpid(child,&status,0)==child && WIFEXITED(status) && WEXITSTATUS(status)==0);
    CHECK(!morecore_open_team(&c,4*N,h));
    uint32_t *a=morecore_data(c);
    CHECK(a && !a[0]);
    unsigned groups[]={1,2,4,8,h,1,4,1,h,1};
    uint64_t single=0, full=0;
    unsigned pass=0;
    for (unsigned g=0;g<sizeof(groups)/sizeof(*groups);g++) {
        unsigned active=groups[g]<=h ? groups[g] : h;
        for (unsigned j=0;j<REP;j++) {
            struct morecore_time t;
            CHECK(!morecore_affine(c,active,2,1,1,&t));
            ++pass;
            for (unsigned i=0;i<N;i++) CHECK(a[i]==pass*2);
            if (g==8) full+=t.compute_ns;
            if (g==9) single+=t.compute_ns;
        }
    }
    CHECK(!morecore_close(c));
    printf("Alternating PASS jobs=%u harts=%u mean_us=%.2f subsequent_one_hart_us=%.2f\n",
           pass,h,full/(1000.0*REP),single/(1000.0*REP));
}

static void floating(unsigned h, unsigned n)
{
    struct morecore *c;
    struct morecore_time t;
    CHECK(!morecore_open(&c,n*8));
    float *x=morecore_data(c);
    CHECK(x);
    float *y=x+n;
    for (unsigned i=0;i<n;i++) {
        x[i]=(float)(i%257);
        y[i]=(float)(i%17);
    }
    CHECK(!morecore_saxpy(c,h,32,0.125f,&t));
    CHECK(t.compute_ns>0);
    for (unsigned i=0;i<n;i++) {
        CHECK(x[i]==(float)(i%257));
        CHECK(y[i]==(float)((i%17)+4*(i%257)));
    }
    printf("SAXPY n=%u harts=%u rounds=32 compute_ns=%" PRIu64
           " release_ns=%" PRIu64 "\n",n,h,t.compute_ns,t.release_ns);
    CHECK(!morecore_close(c));
}

int main(int argc,char **argv)
{
    unsigned h=argc==2 ? strtoul(argv[1],NULL,10) : 1;
    CHECK(h>=1 && h<=32);
    integers(h);
    alternating(h);
    floating(h,1);
    floating(h,7);
    floating(h,102431);
    puts("libmorecore PASS: controller lock, fork, non-page lengths, integer and fused float");
    return 0;
}
