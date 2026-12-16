#define _GNU_SOURCE
#include <errno.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>
#include "barrier.h"

extern int fpctx(unsigned);
enum { MAX_HARTS=32, MAX_WORK=2*MAX_HARTS };
struct shared {
    struct start_barrier start;
    unsigned count;
    unsigned cas_count __attribute__((aligned(64)));
    unsigned slots[MAX_WORK] __attribute__((aligned(64)));
    unsigned data[] __attribute__((aligned(64)));
};

static unsigned pattern(unsigned x, unsigned id) {
    x ^= 0x94d049bbU * (id+1u);
    x = (x ^ (x>>16))*0x85ebca6bU;
    x = (x ^ (x>>13))*0xc2b2ae35U;
    return x ^ (x>>16);
}

static int worker(struct shared *p,int id,int n,int rounds,unsigned words) {
    cpu_set_t mask;
    CPU_ZERO(&mask);
    CPU_SET(id%n,&mask);
    if(sched_setaffinity(0,sizeof(mask),&mask)) return 10;
    unsigned *chunk=&p->data[id*words];
    for(unsigned j=0;j<words;j++) chunk[j]=pattern(j,id);
    arrive(&p->start,2*n);
    int src=(id+1)%(2*n);
    for(unsigned j=0;j<words;j++)
        if(p->data[src*words+j]!=pattern(j,src)) return 11;
    for(int j=0;j<rounds;j++){
        unsigned x=pattern(j,id);
        if(fpctx(x)) return 12;
        __atomic_fetch_add(&p->count,1,__ATOMIC_SEQ_CST);
        unsigned old=__atomic_load_n(&p->cas_count,__ATOMIC_RELAXED);
        while(!__atomic_compare_exchange_n(&p->cas_count,&old,old+1,0,
                                          __ATOMIC_ACQ_REL,__ATOMIC_RELAXED)) {}
        p->slots[id]=x;
    }
    unsigned here;
    if(syscall(SYS_getcpu,&here,NULL,NULL) || here!=(unsigned)(id%n)) return 13;
    return 0;
}

int main(int argc,char **argv){
    int n=sysconf(_SC_NPROCESSORS_ONLN);
    int rounds=argc>1 ? atoi(argv[1]) : 16;
    int kib=argc>2 ? atoi(argv[2]) : 64;
    if(n<1 || n>MAX_HARTS || rounds<1 || rounds>100000 || kib<1 || kib>2048) return 2;
    unsigned words=256u*kib, total=2*n*rounds;
    size_t len=sizeof(struct shared)+2*n*words*sizeof(unsigned);
    struct shared *p=mmap(NULL,len,PROT_READ|PROT_WRITE,MAP_SHARED|MAP_ANONYMOUS,-1,0);
    if(p==MAP_FAILED){perror("mmap");return 2;}
    printf("SMP test %d harts, %d workers, %d KiB, %d FP yields per worker\n",
           n,2*n,2*n*kib,rounds);
    fflush(stdout);
    pid_t child[MAX_WORK]={0};
    int started=0,failed=0;
    for(int i=0;i<2*n;i++){
        pid_t t=fork();
        if(t<0){perror("fork");failed=1;break;}
        if(!t){alarm(300);_exit(worker(p,i,n,rounds,words));}
        child[started++]=t;
    }
    while(started){
        if(failed) for(int i=0;i<2*n;i++) if(child[i]) kill(child[i],SIGTERM);
        int status;
        pid_t pid=wait(&status);
        if(pid<0){if(errno==EINTR) continue;perror("wait");return 2;}
        for(int i=0;i<2*n;i++) if(child[i]==pid){
            if(status){fprintf(stderr,"worker %d status 0x%x\n",i,status);failed=1;}
            child[i]=0;
        }
        started--;
    }
    for(int i=0;i<2*n;i++) if(p->slots[i]!=pattern(rounds-1,i)) failed=1;
    if(p->start.ready!=(unsigned)(2*n) || p->count!=total || p->cas_count!=total) failed=1;
    printf("SMP %s ready=%u AMO=%u CAS=%u expected=%u FP32/FP64 FCSR and shared memory\n",
           failed?"FAIL":"PASS",p->start.ready,p->count,p->cas_count,total);
    return failed;
}
