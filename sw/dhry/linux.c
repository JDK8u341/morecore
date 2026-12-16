#define _GNU_SOURCE
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#include <errno.h>
#include <sched.h>
#include <sys/wait.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include "dhry.h"
#include "../barrier.h"

extern int errors;
struct result {
    uint64_t start,stop;
    unsigned actual,ok;
} __attribute__((aligned(64)));
struct sync_area {
    struct result slot[32];
    struct start_barrier barrier;
};
static struct sync_area *shared;
static int me,ncpu;
static uint64_t now(void){
    struct timespec t;
    if(clock_gettime(CLOCK_MONOTONIC_RAW,&t)) _exit(11);
    return (uint64_t)t.tv_sec*1000000000u+t.tv_nsec;
}
uint64_t bench_begin(void){
    arrive(&shared->barrier,ncpu);
    return now();
}
uint64_t bench_end(void){return now();}
int bench_result(uint64_t start,uint64_t stop){
    struct result *r=&shared->slot[me];
    r->start=start; r->stop=stop;
    if(syscall(SYS_getcpu,&r->actual,NULL,NULL)<0) return 2;
    r->ok=!errors && stop>start && r->actual==(unsigned)me;
    return !r->ok;
}
static void fatal(const char *msg){perror(msg); exit(2);}
int main(int argc,char **argv){
    int online=sysconf(_SC_NPROCESSORS_ONLN);
    ncpu=argc>1?atoi(argv[1]):online;
    int n=argc>2?atoi(argv[2]):2000000;
    if(ncpu<1||ncpu>online||ncpu>32||n<1||n>100000000) return 2;
    shared=mmap(NULL,sizeof(*shared),PROT_READ|PROT_WRITE,MAP_SHARED|MAP_ANONYMOUS,-1,0);
    if(shared==MAP_FAILED) fatal("mmap");
    printf("Dhrystone 2.1 Linux RV32, %d workers, %d runs each\n",ncpu,n);
    fflush(stdout);
    pid_t child[32];
    int started=0,failed=0;
    for(me=0;me<ncpu;me++){
        pid_t p=fork();
        if(p<0){perror("fork");failed=1;break;}
        if(!p){
            cpu_set_t cpus;
            CPU_ZERO(&cpus); CPU_SET(me,&cpus);
            if(sched_setaffinity(0,sizeof(cpus),&cpus)) _exit(10);
            alarm(300);
            _exit(dhry(n));
        }
        child[started++]=p;
    }
    int remaining=started;
    while(remaining){
        if(failed) for(int i=0;i<started;i++) if(child[i]>0) kill(child[i],SIGTERM);
        int status=0;
        pid_t pid=wait(&status);
        if(pid<0){if(errno==EINTR)continue;fatal("wait");}
        for(int i=0;i<started;i++) if(child[i]==pid) child[i]=0;
        if(!WIFEXITED(status)||WEXITSTATUS(status)!=0){
            fprintf(stderr,"worker %d status 0x%x\n",pid,status);
            failed=1;
        }
        --remaining;
    }
    if(failed){puts("DHRY FAIL worker");return 1;}
    uint64_t first=UINT64_MAX,last=0,latest_start=0,earliest_stop=UINT64_MAX,shortest=UINT64_MAX;
    for(int i=0;i<ncpu;i++){
        struct result *r=&shared->slot[i];
        if(!r->ok){puts("DHRY FAIL validation");return 1;}
        printf("cpu %2u start_ns=%llu end_ns=%llu checked\n",r->actual,r->start,r->stop);
        if(r->start<first) first=r->start;
        if(r->stop>last) last=r->stop;
        if(r->start>latest_start) latest_start=r->start;
        if(r->stop<earliest_stop) earliest_stop=r->stop;
        if(r->stop-r->start<shortest) shortest=r->stop-r->start;
    }
    if(earliest_stop<=latest_start){puts("DHRY FAIL no overlap");return 1;}
    uint64_t total=(uint64_t)n*ncpu, ns=last-first;
    uint64_t dps=total*1000000000ull/ns;
    uint64_t mdmips=dps*1000/1757;
    printf("DHRY %s total=%llu elapsed_ns=%llu overlap_ns=%llu Dhrystones/s=%llu DMIPS=%llu.%03llu\n",
        shortest>=2000000000ull?"PASS":"SHORT",total,ns,earliest_stop-latest_start,
        dps,mdmips/1000,mdmips%1000);
    return 0;
}
