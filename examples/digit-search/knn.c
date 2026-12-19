// SPDX-License-Identifier: Apache-2.0
// Exact 1-NN classification / retrieval with gallery or query partitioning.
#define _GNU_SOURCE
#include <errno.h>
#include <inttypes.h>
#include <limits.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#if defined(__ARM_NEON)
#include <arm_neon.h>
#endif

enum { G = 3823, Q = 1797, D = 64, MAXCPU = 64, PITCH = (Q+15)/16*16 };
enum kernel { PLAIN, PAIR, CUT, NEON, TILE, QUERY };
struct row { uint8_t x[D]; uint8_t label; };
struct pair { uint32_t v[D/2]; };
struct worker { int id, cpu; pthread_t tid; };

static struct row data[G+Q];
static uint8_t pixels[G+Q][D] __attribute__((aligned(64)));
static struct pair panel[G+Q] __attribute__((aligned(64)));
static uint16_t norms[G+Q];
static uint8_t answer[Q*4];
static uint32_t local[MAXCPU][PITCH] __attribute__((aligned(64)));
static uint32_t result[PITCH] __attribute__((aligned(64)));
static struct worker workers[MAXCPU];
static pthread_barrier_t barrier;
static int threads, queries, rounds, offset;
static enum kernel kernel;

static int64_t micros(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) { perror("clock"); exit(2); }
    return (int64_t)t.tv_sec*1000000 + t.tv_nsec/1000;
}
static void check(int rc, const char *what) {
    if (rc) { fprintf(stderr, "%s: %s\n", what, strerror(rc)); exit(2); }
}
static void readfile(const char *name, void *p, size_t n) {
    FILE *f = fopen(name, "rb");
    if (!f || fread(p,1,n,f) != n || fgetc(f) != EOF || ferror(f)) {
        fprintf(stderr, "bad file: %s\n", name); exit(2);
    }
    fclose(f);
}

static uint16_t order[D];
static void setup(void) {
    // Estimate variance on the gallery only. No test labels influence the layout.
    int64_t scores[D];
    for (int d=0; d<D; ++d) {
        order[d]=d;
        if (kernel != CUT) continue;
        int64_t sum=0, sq=0;
        for (int j=0; j<G; ++j) {
            unsigned x=data[j].x[d];
            sum+=x;
            sq+=x*x;
        }
        scores[d]=G*sq-sum*sum;
        int k=d;
        while (k && scores[order[k-1]]<scores[d]) {
            order[k]=order[k-1]; --k;
        }
        order[k]=d;
    }
}

#include "tile.h"

static void pack(int start, int count) {
    if (kernel==TILE || kernel==QUERY) { tile_pack(start,count); return; }
    for (int j=start; j<start+count; ++j) {
        const uint8_t *x=data[j].x;
        if (kernel == PAIR) {
            unsigned norm=0;
            for (int d=0; d<D; d+=2) {
                unsigned a=x[d], b=x[d+1];
                norm+=a*a+b*b;
                panel[j].v[d/2]=j<G ? a+(b<<16) : b+(a<<16);
            }
            norms[j]=norm;
        } else if (kernel == CUT) {
            for (int d=0; d<D; ++d) pixels[j][d]=x[order[d]];
        } else {
            memcpy(pixels[j],x,D);
        }
    }
}

static inline uint32_t take(uint32_t old, unsigned distance, unsigned index) {
    uint32_t key=(distance<<16)|index;
    return key < old ? key : old;
}

static inline unsigned sq(int z) { return z*z; }

static unsigned direct(const uint8_t *x, const uint8_t *y) {
    unsigned sum=0;
    for (int i=0; i<D; ++i) sum+=sq(x[i]-y[i]);
    return sum;
}

static inline unsigned partial(const uint8_t *x, const uint8_t *y, unsigned limit) {
    unsigned sum=0;
    for (int k=0; k<D; k+=8) {
        unsigned a=sq(x[k+0]-y[k+0])+sq(x[k+1]-y[k+1]);
        unsigned b=sq(x[k+2]-y[k+2])+sq(x[k+3]-y[k+3]);
        unsigned c=sq(x[k+4]-y[k+4])+sq(x[k+5]-y[k+5]);
        unsigned d=sq(x[k+6]-y[k+6])+sq(x[k+7]-y[k+7]);
        sum+=(a+b)+(c+d);
        if (sum>=limit) break; // ties keep the earlier gallery ID
    }
    return sum;
}

#ifdef __ARM_NEON
static inline unsigned neon(const uint8_t *x, const uint8_t *y) {
    uint16x8_t s=vdupq_n_u16(0);
    for (int i=0; i<D; i+=16) {
        uint8x16_t d=vabdq_u8(vld1q_u8(x+i),vld1q_u8(y+i));
        s=vmlal_u8(s,vget_low_u8(d),vget_low_u8(d));
        s=vmlal_u8(s,vget_high_u8(d),vget_high_u8(d));
    }
    uint32x4_t a=vpaddlq_u16(s);
    uint32x2_t b=vadd_u32(vget_high_u32(a),vget_low_u32(a));
    return vget_lane_u32(vpadd_u32(b,b),0);
}
#endif

// Two useful products per standard RV32M MUL. Modulo 2^32 arithmetic is
// intentional. Sum of low cross terms <= 32*16*16, hence no carry into
// the high 16 bits, where sum(x_i*y_i) <= 64*16*16 also cannot overflow.
static inline unsigned distance(unsigned q, unsigned j, uint32_t acc) {
    return norms[q]+norms[j]-2*(acc>>16);
}

static void pairs(unsigned lo, unsigned hi, uint32_t *restrict best) {
    int i=0;
    for (; i+3<queries; i+=4) {
        unsigned q=G+offset+i;
        uint32_t a=UINT32_MAX, b=a, c=a, d=a;
        for (unsigned j=lo; j<hi; ++j) {
            uint32_t u=0,v=0,w=0,z=0;
            for (int k=0; k<D/2; ++k) {
                uint32_t x=panel[j].v[k];
                u+=x*panel[q].v[k];
                v+=x*panel[q+1].v[k];
                w+=x*panel[q+2].v[k];
                z+=x*panel[q+3].v[k];
            }
            a=take(a,distance(q,j,u),j);
            b=take(b,distance(q+1,j,v),j);
            c=take(c,distance(q+2,j,w),j);
            d=take(d,distance(q+3,j,z),j);
        }
        best[i]=a; best[i+1]=b; best[i+2]=c; best[i+3]=d;
    }
    for (; i<queries; ++i) {
        unsigned q=G+offset+i;
        uint32_t key=UINT32_MAX;
        for (unsigned j=lo; j<hi; ++j) {
            uint32_t s=0;
            for (int k=0; k<D/2; ++k) s+=panel[j].v[k]*panel[q].v[k];
            key=take(key,distance(q,j,s),j);
        }
        best[i]=key;
    }
}

static void work(int id) {
    if (kernel==TILE) { tiled(id); return; }
    if (kernel==QUERY) { query_partition(id); return; }
    unsigned lo=G*id/threads, hi=G*(id+1)/threads;
    uint32_t *best=local[id];
    if (kernel==PAIR) { pairs(lo,hi,best); return; }
    for (int i=0; i<queries; ++i) {
        const uint8_t *q=pixels[G+offset+i];
        uint32_t key=UINT32_MAX;
        if (kernel==CUT) {
            for (unsigned j=lo; j<hi; ++j)
                key=take(key,partial(q,pixels[j],key>>16),j);
#ifdef __ARM_NEON
        } else if (kernel==NEON) {
            for (unsigned j=lo; j<hi; ++j)
                key=take(key,neon(q,pixels[j]),j);
#endif
        } else {
            for (unsigned j=lo; j<hi; ++j)
                key=take(key,direct(q,pixels[j]),j);
        }
        best[i]=key;
    }
}

static void sync_workers(void) {
    int code=pthread_barrier_wait(&barrier);
    if (code!=PTHREAD_BARRIER_SERIAL_THREAD) check(code,"barrier");
}

static void *run(void *arg) {
    struct worker *w=arg;
    if (w->cpu>=0) {
        cpu_set_t mask;
        CPU_ZERO(&mask);
        CPU_SET(w->cpu,&mask);
        check(sched_setaffinity(0,sizeof mask,&mask) ? errno : 0,"helper affinity");
    }
    for (int i=0; i<rounds; ++i) {
        sync_workers();
        work(w->id);
        sync_workers();
    }
    return NULL;
}
static int number(const char *text, int max) {
    char *end;
    long n=strtol(text,&end,10);
    if (*end || n<1 || n>max) { fprintf(stderr,"bad argument: %s\n",text); exit(2); }
    return (int)n;
}
int main(int argc, char **argv) {
    int64_t start=micros();
    if (argc!=5) {
        fprintf(stderr,"usage: knn plain|cut|pair|tile|query|neon threads queries repeats\n");
        return 2;
    }
    if (!strcmp(argv[1],"plain")) kernel=PLAIN;
    else if (!strcmp(argv[1],"tile")) kernel=TILE;
    else if (!strcmp(argv[1],"query")) kernel=QUERY;
    else if (!strcmp(argv[1],"cut")) kernel=CUT;
    else if (!strcmp(argv[1],"pair")) kernel=PAIR;
#ifdef __ARM_NEON
    else if (!strcmp(argv[1],"neon")) kernel=NEON;
#endif
    else { fprintf(stderr,"unsupported kernel\n"); return 2; }
    threads=number(argv[2],MAXCPU);
    queries=number(argv[3],Q);
    rounds=number(argv[4],10000);
    readfile("digits.dat",data,sizeof(data));
    for (int j=0; j<G+Q; ++j) {
        if (data[j].label>9) return 2;
        for (int i=0; i<D; ++i) if (data[j].x[i]>16) return 2;
    }
    setup(); pack(0,G);
    int cpus[MAXCPU], pinned=0;
    const char *pin=getenv("MC_PIN");
    if (pin && !strcmp(pin,"1") && threads>1) {
        int caller=sched_getcpu();
        cpu_set_t allowed;
        check(sched_getaffinity(0,sizeof allowed,&allowed) ? errno : 0,"allowed CPUs");
        if (caller<0 || CPU_COUNT(&allowed)<threads) {
            fprintf(stderr,"not enough allowed CPUs for pinning\n");
            return 2;
        }
        for (int j=CPU_SETSIZE-1; j>=0 && pinned<threads-1; --j)
            if (CPU_ISSET(j,&allowed) && j!=caller) cpus[pinned++]=j;
        cpu_set_t one;
        CPU_ZERO(&one);
        CPU_SET(caller,&one);
        check(sched_setaffinity(0,sizeof one,&one) ? errno : 0,"main affinity");
    }
    check(pthread_barrier_init(&barrier,NULL,threads),"barrier init");
    for (int i=1; i<threads; ++i) {
        workers[i].id=i;
        workers[i].cpu=pinned ? cpus[i-1] : -1;
        check(pthread_create(&workers[i].tid,NULL,run,&workers[i]),"thread");
    }
    int64_t ready=micros();
    printf("MODEL kernel=%s workers=%d setup_us=%" PRId64 "\n",argv[1],threads,ready-start);
    readfile("expected.dat",answer,sizeof(answer));
    for (int r=0; r<rounds; ++r) {
        int64_t begin=micros();
        offset=(r*queries)%(Q-queries+1);
        pack(G+offset,queries);
        if (threads>1) sync_workers();
        work(0);
        if (threads>1) sync_workers();
        if (kernel!=QUERY) for (int i=0; i<queries; ++i) {
            uint32_t a=local[0][i];
            for (int k=1; k<threads; ++k)
                if (local[k][i]<a) a=local[k][i];
            result[i]=a;
        }
        int64_t usec=micros()-begin;
        int correct=0;
        for (int i=0; i<queries; ++i) {
            const uint8_t *p=answer+4*(offset+i);
            uint32_t wanted=p[0]+(p[1]<<8)+(p[2]<<16)+((uint32_t)p[3]<<24);
            uint32_t id=result[i]&65535;
            if (id>=G || result[i]!=wanted) {
                fprintf(stderr,"mismatch q=%d result=%08x expected=%08x\n",offset+i,result[i],wanted);
                return 1;
            }
            correct+=data[id].label==data[G+offset+i].label;
        }
        printf("SEARCH kernel=%s workers=%d q=%d round=%d start=%d elapsed_us=%" PRId64
               " correct=%d checked=%d\n",argv[1],threads,queries,r,offset,usec,correct,queries);
        fflush(stdout);
    }
    for (int i=1; i<threads; ++i) check(pthread_join(workers[i].tid,NULL),"join");
    check(pthread_barrier_destroy(&barrier),"destroy");
    return 0;
}
