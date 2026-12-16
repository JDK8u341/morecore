// SPDX-License-Identifier: Apache-2.0
// Transfer four dirty lines between changing pairs of Linux CPUs.
// One producer owns each page. Its acknowledgement is on a fifth line.
// All pages use the same set indexes in the private caches.
#define _GNU_SOURCE
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
#include "barrier.h"

enum { LIMIT=32, WORDS=64 };
struct page {
    unsigned seq;
    volatile uint32_t data[WORDS] __attribute__((aligned(64)));
} __attribute__((aligned(4096)));
_Static_assert(sizeof(struct page)==4096,"one page per sender");
static struct page box[LIMIT];
static struct start_barrier sync_start;
static unsigned n,rounds;

static uint32_t pattern(unsigned id,unsigned gen,unsigned index) {
    uint32_t a=gen*0x9e3779b9u + id*0x85ebca6bu + index*0x27d4eb2du;
    a ^= a>>16; a *= 0x846ca68bu;
    return a^(a>>13);
}

static void wait_seq(unsigned id,unsigned goal) {
    struct page *p=box+id;
    time_t deadline=0;
    for (unsigned i=1;;++i) {
        unsigned observed=__atomic_load_n(&p->seq,__ATOMIC_ACQUIRE);
        if (observed==goal) return;
        if ((i&4095)==0) {
            struct timespec now;
            if (clock_gettime(CLOCK_MONOTONIC,&now)) _exit(10);
            if (!deadline) deadline=now.tv_sec+30;
            if (now.tv_sec>deadline || observed>goal) {
                fprintf(stderr,"stuck at sender %u seq %u expected %u\n",id,observed,goal);
                _exit(11);
            }
            sched_yield();
        }
    }
}

static void *exchange(void *arg) {
    unsigned id=(uintptr_t)arg;
    cpu_set_t mask;
    CPU_ZERO(&mask);
    CPU_SET(id,&mask);
    if (sched_setaffinity(0,sizeof(mask),&mask)) _exit(12);
    arrive(&sync_start,n);
    struct page *out=box+id;
    unsigned distance=1;
    for (unsigned r=0;r<rounds;r++) {
        unsigned src=(id+n-distance)%n;
        struct page *in=box+src;
        wait_seq(id,2*r);
        for (unsigned j=0;j<WORDS;j++) out->data[j]=pattern(id,r,j);
        __atomic_store_n(&out->seq,2*r+1,__ATOMIC_RELEASE);
        wait_seq(src,2*r+1);
        for (unsigned j=0;j<WORDS;j++) {
            unsigned k=(j*23u+r)%WORDS;
            uint32_t want=pattern(src,r,k), got=in->data[k];
            if (got!=want) {
                fprintf(stderr,"CPU %u sender %u round %u word %u got %08x expected %08x\n",
                        id,src,r,k,got,want);
                _exit(13);
            }
        }
        __atomic_store_n(&in->seq,2*r+2,__ATOMIC_RELEASE);
        if (++distance==n) distance=1;
    }
    wait_seq(id,2*rounds);
    unsigned actual;
    if (syscall(SYS_getcpu,&actual,NULL,NULL) || actual!=id) _exit(14);
    return NULL;
}

int main(int argc,char **argv) {
    n=sysconf(_SC_NPROCESSORS_ONLN);
    rounds=argc==2 ? (unsigned)atoi(argv[1]) : 1024;
    if (argc>2 || n<2 || n>LIMIT || rounds<n-1 || rounds>1000000) return 2;
    pthread_t workers[LIMIT];
    printf("Sharing %u lines per transfer among %u CPUs, %u rounds\n",WORDS/16,n,rounds);
    fflush(stdout);
    for (unsigned i=1;i<n;i++)
        if (pthread_create(workers+i,NULL,exchange,(void *)(uintptr_t)i)) _exit(15);
    exchange(NULL);
    for (unsigned i=1;i<n;i++)
        if (pthread_join(workers[i],NULL)) return 16;
    printf("HANDOFF PASS %u CPUs, %u messages, %u words\n",n,n*rounds,n*rounds*WORDS);
    return 0;
}
