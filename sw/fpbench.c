// SPDX-License-Identifier: Apache-2.0
// Mixed F/D throughput under Linux, including syscall and interrupt costs.
// The measured loop and its eight independent chains are shared with
// the bare-metal comparison. Every process has its own seeds and FCSR.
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

extern int fd_loop(unsigned hart,unsigned loops);

enum { LIMIT=32 };
struct sample {
    uint64_t begin,end;
} __attribute__((aligned(64)));
struct run {
    struct start_barrier gate;
    struct sample data[LIMIT];
};
static uint64_t now(void){
    struct timespec t;
    if(clock_gettime(CLOCK_MONOTONIC_RAW,&t)<0) _exit(11);
    return (uint64_t)t.tv_sec*1000000000u+t.tv_nsec;
}
static int worker(struct run *r,unsigned id,unsigned workers,unsigned loops){
    cpu_set_t cpus;
    CPU_ZERO(&cpus); CPU_SET(id,&cpus);
    if(sched_setaffinity(0,sizeof(cpus),&cpus)) return 12;
    unsigned mode=(id%5)<<5,actual=0,status=0;
    __asm__ volatile("fscsr %0" :: "r"(mode) : "memory");
    arrive(&r->gate,workers);
    uint64_t start=now();
    int bad=fd_loop(id,loops);
    uint64_t stop=now();
    __asm__ volatile("frcsr %0" : "=r"(status) :: "memory");
    if(bad || status!=mode) return 13;
    if(syscall(SYS_getcpu,&actual,NULL,NULL)<0 || actual!=id || stop<=start) return 14;
    r->data[id]=(struct sample){.begin=start,.end=stop};
    return 0;
}
int main(int argc,char **argv){
    int online=sysconf(_SC_NPROCESSORS_ONLN);
    int n=argc>1 ? atoi(argv[1]) : online;
    int loops=argc>2 ? atoi(argv[2]) : 4096;
    if(n<1 || n>online || n>LIMIT || loops<1 || loops>65536) return 2;
    struct run *r=mmap(NULL,sizeof(*r),PROT_READ|PROT_WRITE,MAP_SHARED|MAP_ANONYMOUS,-1,0);
    if(r==MAP_FAILED) return 3;
    pid_t pids[LIMIT]={0};
    int failed=0,left=0;
    for(int i=0;i<n;i++){
        pid_t pid=fork();
        if(pid<0){ failed=1; break; }
        if(!pid){ alarm(300); _exit(worker(r,i,n,loops)); }
        pids[i]=pid;
        ++left;
    }
    while(left){
        if(failed) for(int i=0;i<n;i++) if(pids[i]>0) kill(pids[i],SIGKILL);
        int status;
        pid_t pid=wait(&status);
        if(pid<0){ if(errno==EINTR) continue; return 4; }
        for(int i=0;i<n;i++) if(pids[i]==pid){
            pids[i]=0;
            if(status && !failed) fprintf(stderr,"fpbench cpu=%d status=%x\n",i,status);
        }
        if(status) failed=1;
        --left;
    }
    if(failed) return 5;
    uint64_t a=UINT64_MAX,b=0,c=0,d=UINT64_MAX;
    for(int i=0;i<n;i++){
        struct sample s=r->data[i];
        if(!s.begin || s.end<=s.begin) return 6;
        if(s.begin<a) a=s.begin;
        if(s.end>b) b=s.end;
        if(s.begin>c) c=s.begin;
        if(s.end<d) d=s.end;
        printf("FMA hart=%d begin=%" PRIu64 " end=%" PRIu64 "\n",i,s.begin,s.end);
    }
    if(d<=c) return 7;
    uint64_t count=(uint64_t)n*loops*128;
    // One multiplication and one addition per FMA. Keep time arithmetic
    // integer so reporting never changes the tested floating-point state.
    uint64_t kflops=count*2000000/(b-a);
    printf("FMA PASS %d CPUs loops=%d instructions=%" PRIu64 " elapsed_ns=%" PRIu64
           " overlap_ns=%" PRIu64 " MFLOPS=%" PRIu64 ".%03" PRIu64 "\n",
           n,loops,count,b-a,d-c,kflops/1000,kflops%1000);
    return 0;
}
