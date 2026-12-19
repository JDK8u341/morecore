// SPDX-License-Identifier: Apache-2.0
// One outstanding request per PL client. The packed gallery is read-only.
#define _GNU_SOURCE
#include <errno.h>
#include <inttypes.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { G = 3823, Q = 1797, D = 64, K = D/2, MAX_CLIENTS = 32, LANES = 4 };
struct row { uint8_t x[D], label; };
struct group { uint32_t v[K][LANES]; };
struct observation { int64_t begin, end; uint32_t result; };
struct client { pthread_t tid; int index, cpu; struct observation *log; };
static struct row data[G+Q];
static struct group gallery[(G+LANES-1)/LANES] __attribute__((aligned(4096)));
static uint32_t bias[(G+LANES-1)/LANES*LANES];
static struct client clients[MAX_CLIENTS];
static pthread_barrier_t prepared, start;
static int count, pin;

static void check(int code, const char *what)
{
    if (code) { fprintf(stderr,"%s: %s\n",what,strerror(code)); exit(2); }
}

static int64_t now(void)
{
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC,&t)) { perror("clock_gettime"); exit(2); }
    return (int64_t)t.tv_sec*1000000+t.tv_nsec/1000;
}

static void load(const char *name, void *dst, size_t bytes)
{
    FILE *f=fopen(name,"rb");
    if (!f || fread(dst,1,bytes,f)!=bytes || fgetc(f)!=EOF || ferror(f) || fclose(f)) {
        fprintf(stderr,"bad file: %s\n",name);
        exit(2);
    }
}

static void prepare(void)
{
    load("digits.dat",data,sizeof data);
    for (unsigned i=0; i<G+Q; ++i) {
        const uint8_t *x=data[i].x;
        if (data[i].label>9) exit(2);
        for (int d=0; d<D; ++d) if (x[d]>16) exit(2);
        if (i>=G) continue;
        unsigned sum=0;
        for (int k=0; k<K; ++k) {
            unsigned a=x[2*k], b=x[2*k+1];
            gallery[i/LANES].v[k][i%LANES]=a+(b<<16);
            sum+=a*a+b*b;
        }
        bias[i]=((sum+16384U)<<16)+i;
    }
    for (unsigned i=G; i<sizeof bias/sizeof *bias; ++i) bias[i]=(49151U<<16)+i;
}

static inline uint32_t smaller(uint32_t a, uint32_t b) { return a<b ? a:b; }

// Inputs are in 0..16. The low half accumulates at most 8192, so the
// high half of each sum is the exact dot product, at most 16384. The
// 16384 bias keeps all distances nonnegative until the final addition.
static uint32_t search(const uint8_t *x)
{
    uint32_t q[K], norm=0, best=UINT32_MAX;
    for (int k=0; k<K; ++k) {
        unsigned a=x[2*k], b=x[2*k+1];
        q[k]=b+(a<<16);
        norm+=a*a+b*b;
    }
    for (unsigned j=0; j<G; j+=LANES) {
        const struct group *g=&gallery[j/LANES];
        uint32_t a=0,b=0,c=0,d=0;
        for (int k=0; k<K; ++k) {
            a+=q[k]*g->v[k][0];
            b+=q[k]*g->v[k][1];
            c+=q[k]*g->v[k][2];
            d+=q[k]*g->v[k][3];
        }
        uint32_t lo=smaller(bias[j]-((a&0xffff0000U)<<1),bias[j+1]-((b&0xffff0000U)<<1));
        uint32_t hi=smaller(bias[j+2]-((c&0xffff0000U)<<1),bias[j+3]-((d&0xffff0000U)<<1));
        best=smaller(best,smaller(lo,hi));
    }
    return best+((norm-16384U)<<16);
}

static void meet(pthread_barrier_t *b)
{
    int rc=pthread_barrier_wait(b);
    if (rc!=PTHREAD_BARRIER_SERIAL_THREAD) check(rc,"barrier");
}

static void *client(void *arg)
{
    struct client *c=arg;
    if (pin) {
        cpu_set_t one;
        CPU_ZERO(&one);
        CPU_SET(c->cpu,&one);
        if (sched_setaffinity(0,sizeof one,&one)) check(errno,"pin");
    }
    struct observation *out=c->log;
    memset(out,0,((Q+count-1)/count)*sizeof *out);
    meet(&prepared);
    meet(&start);
    for (int q=c->index; q<Q; q+=count, ++out) {
        out->begin=now();
        out->result=search(data[G+q].x);
        out->end=now();
    }
    return NULL;
}

int main(int argc, char **argv)
{
    int64_t t0=now();
    if (argc!=2) { fprintf(stderr,"usage: interactive clients\n"); return 2; }
    char *end;
    long n=strtol(argv[1],&end,10);
    if (*end || n<1 || n>MAX_CLIENTS) return 2;
    count=(int)n;
    pin=getenv("MC_PIN") && !strcmp(getenv("MC_PIN"),"1");
    prepare();
    cpu_set_t allowed;
    if (sched_getaffinity(0,sizeof allowed,&allowed)) check(errno,"getaffinity");
    if (pin && CPU_COUNT(&allowed)<count) { fprintf(stderr,"too few CPUs\n"); return 2; }
    check(pthread_barrier_init(&prepared,NULL,count+1),"init");
    check(pthread_barrier_init(&start,NULL,count+1),"init");
    // Keep log writes of separate clients on disjoint cache lines.
    const size_t stride=(((Q+count-1)/count+7)/8)*8;
    struct observation *log;
    check(posix_memalign((void **)&log,64,count*stride*sizeof *log),"allocate");
    int cpu=CPU_SETSIZE;
    for (int i=0; i<count; ++i) {
        if (pin) { do { --cpu; } while (!CPU_ISSET(cpu,&allowed)); }
        clients[i].index=i;
        clients[i].cpu=pin ? cpu:-1;
        clients[i].log=log+i*stride;
        check(pthread_create(&clients[i].tid,NULL,client,&clients[i]),"create");
    }
    meet(&prepared);
    int64_t go=now();
    meet(&start);
    for (int i=0; i<count; ++i) check(pthread_join(clients[i].tid,NULL),"join");
    int64_t done=now();
    check(pthread_barrier_destroy(&prepared),"destroy");
    check(pthread_barrier_destroy(&start),"destroy");
    // Load reference data only after all clients have finished.
    uint8_t answers[4*Q];
    load("expected.dat",answers,sizeof answers);
    int hits=0;
    for (int q=0; q<Q; ++q) {
        const uint8_t *p=answers+4*q;
        uint32_t wanted=p[0]+(p[1]<<8)+(p[2]<<16)+((uint32_t)p[3]<<24);
        uint32_t value=clients[q%count].log[q/count].result;
        unsigned id=value&65535U;
        if (id>=G || value!=wanted) { fprintf(stderr,"mismatch q=%d\n",q); free(log); return 1; }
        hits+=data[id].label==data[G+q].label;
    }
    printf("CLIENTS count=%d pin=%d setup_us=%" PRId64 " active_us=%" PRId64 "\n",
           count,pin,go-t0,done-go);
    for (int q=0; q<Q; ++q) {
        const struct observation *s=&clients[q%count].log[q/count];
        printf("%d %d %d %" PRId64 " %" PRId64 " %u\n",
               q,q%count,clients[q%count].cpu,s->begin-go,s->end-go,s->result);
    }
    printf("CLIENTS PASS checked=%d correct=%d\n",Q,hits);
    free(log);
    return 0;
}
