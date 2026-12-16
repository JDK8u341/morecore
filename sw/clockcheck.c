// SPDX-License-Identifier: Apache-2.0
// Concurrent remote CPU accounting and RV32 hardware clock rollover test.
#define _GNU_SOURCE
#include <errno.h>
#include <inttypes.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#include "barrier.h"

enum { MAX_HARTS=32, BILLION=1000000000 };
struct counters {
    pid_t pid;
    unsigned checks,rolls;
    uint64_t thread_ns,wall_ns;
} __attribute__((aligned(64)));
struct shared {
    struct start_barrier begin,end;
    struct counters cpu[MAX_HARTS];
};
static uint64_t raw(void){
    uint32_t hi,lo,again;
    do {
        __asm__ volatile ("rdtimeh %0\nrdtime %1\nrdtimeh %2"
                          : "=&r"(hi),"=&r"(lo),"=&r"(again) :: "memory");
    } while(hi!=again);
    return (uint64_t)hi<<32 | lo;
}
static uint64_t ns(clockid_t id){
    struct timespec t;
    if(clock_gettime(id,&t)) _exit(20);
    return (uint64_t)t.tv_sec*BILLION+t.tv_nsec;
}
static uint64_t in_ns(uint64_t ticks,uint32_t hz){
    return ticks/hz*BILLION+(ticks%hz)*BILLION/hz;
}
static int worker(struct shared *p,int me,int count,unsigned seconds,uint32_t hz){
    cpu_set_t mask;
    CPU_ZERO(&mask); CPU_SET(me,&mask);
    if(sched_setaffinity(0,sizeof(mask),&mask)) return 10;
    struct counters *r=&p->cpu[me];
    r->pid=getpid();
    arrive(&p->begin,count);
    clockid_t remote;
    if(clock_getcpuclockid(p->cpu[(me+1)%count].pid,&remote)) return 11;
    uint64_t last_local=ns(CLOCK_THREAD_CPUTIME_ID),local0=last_local;
    uint64_t last_remote=ns(remote);
    uint64_t start=ns(CLOCK_MONOTONIC_RAW),last_wall=start;
    uint64_t tick0=raw(),prev=tick0;
    unsigned checks=0,rolls=0;
    while(last_wall-start<(uint64_t)seconds*BILLION){
        // Allow a long unbroken userspace interval between kernel entries.
        for(volatile unsigned delay=0; delay<16000; ++delay){}
        uint64_t ticks=raw();
        uint64_t wall=ns(CLOCK_MONOTONIC_RAW);
        uint64_t local=ns(CLOCK_THREAD_CPUTIME_ID);
        uint64_t other=ns(remote);
        if(ticks<prev || wall<last_wall) return 12;
        if(local<last_local || other<last_remote) return 13;
        if((uint32_t)ticks<(uint32_t)prev) ++rolls;
        last_wall=wall; last_local=local; last_remote=other; prev=ticks;
        ++checks;
    }
    uint64_t from_time=in_ns(prev-tick0,hz);
    uint64_t span=last_wall-start;
    uint64_t delta=from_time>span ? from_time-span : span-from_time;
    if(delta>BILLION/4) return 14;
    if((uint64_t)seconds*hz>UINT32_MAX && !rolls) return 15;
    if(last_local-local0>span+BILLION/2 || last_local-local0<span/4) return 16;
    unsigned here;
    if(syscall(SYS_getcpu,&here,NULL,NULL) || here!=(unsigned)me) return 17;
    r->thread_ns=last_local-local0; r->wall_ns=span;
    r->checks=checks; r->rolls=rolls;
    arrive(&p->end,count);
    return 0;
}
// Device-tree cells are big endian, even for a little-endian RV32 guest.
static uint32_t timebase(void){
    unsigned char b[4];
    FILE *f=fopen("/sys/firmware/devicetree/base/cpus/timebase-frequency","rb");
    if(!f) return 0;
    int ok=fread(b,1,sizeof b,f)==sizeof b;
    fclose(f);
    if(!ok) return 0;
    return (uint32_t)b[0]<<24 | (uint32_t)b[1]<<16 | (uint32_t)b[2]<<8 | b[3];
}
int main(int argc,char **argv){
    int n=sysconf(_SC_NPROCESSORS_ONLN);
    unsigned seconds=argc>1 ? atoi(argv[1]) : 30;
    uint32_t hz=timebase();
    if(argc>2 && strtoul(argv[2],NULL,10)!=hz){
        fprintf(stderr,"Expected %s Hz but device tree reports %" PRIu32 " Hz\n",argv[2],hz);
        return 2;
    }
    if(n<1 || n>MAX_HARTS || seconds<2 || seconds>300 || hz<1000000) return 2;
    struct shared *p=mmap(NULL,sizeof(*p),PROT_READ|PROT_WRITE,
                          MAP_SHARED|MAP_ANONYMOUS,-1,0);
    if(p==MAP_FAILED) return 3;
    int failed=0,left=0;
    pid_t child[MAX_HARTS]={0};
    for(int i=0;i<n;i++){
        pid_t pid=fork();
        if(pid<0){failed=1;break;}
        if(!pid) _exit(worker(p,i,n,seconds,hz));
        child[i]=pid; ++left;
    }
    while(left){
        if(failed) for(int i=0;i<n;i++) if(child[i]>0) kill(child[i],SIGKILL);
        int status;
        pid_t pid=wait(&status);
        if(pid<0){if(errno==EINTR)continue;return 4;}
        for(int i=0;i<n;i++) if(child[i]==pid) {
            child[i]=0;
            if(status && !failed) fprintf(stderr,"clockcheck cpu=%d status=%x\n",i,status);
        }
        if(status) failed=1;
        --left;
    }
    unsigned samples=0,wraps=0;
    uint64_t shortest=UINT64_MAX,longest=0;
    for(int i=0;i<n;i++){
        struct counters *r=&p->cpu[i];
        samples+=r->checks; wraps+=r->rolls;
        if(r->thread_ns<shortest) shortest=r->thread_ns;
        if(r->thread_ns>longest) longest=r->thread_ns;
        if(!r->checks) failed=1;
    }
    printf("CLOCK %s %d CPUs over %u s, %u checks, %u rdtime wraps, CPU ms %" PRIu64
           "..%" PRIu64 "\n", failed?"FAIL":"PASS",n,seconds,samples,wraps,
           shortest/1000000,longest/1000000);
    return failed;
}
