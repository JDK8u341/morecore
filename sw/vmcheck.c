// Exercise Linux Sv32 with COW, protection faults, unaligned accesses and
// repeated address reuse in one address space spanning all harts.
#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>

enum { PAGE = 4096, STRIDE = 128 * 1024, MAXCPUS = 32, ROUNDS = 20 };
static pthread_barrier_t barrier;
static volatile uint32_t *slot;
static unsigned faults[MAXCPUS];
static void *guard_page;
static void protection_fault(int sig, siginfo_t *info, void *ctx) {
    (void)ctx;
    _exit(sig==SIGSEGV && info->si_code==SEGV_ACCERR && info->si_addr==guard_page ? 77 : 78);
}
static void check(int ok, const char *msg) {
    if(!ok) {perror(msg); exit(1);}
}

static uint32_t load_word(const void *address) {
    uint32_t v;
    __asm__ volatile("lw %0,0(%1)" : "=r"(v) : "r"(address) : "memory");
    return v;
}
static void store_word(void *address, uint32_t v) {
    __asm__ volatile("sw %1,0(%0)" : : "r"(address),"r"(v) : "memory");
}
static void *reader(void *arg) {
    int id=(int)(uintptr_t)arg;
    cpu_set_t mask;
    CPU_ZERO(&mask); CPU_SET(id,&mask);
    if(sched_setaffinity(0,sizeof(mask),&mask)) faults[id]++;
    for(int i=1;i<=ROUNDS;i++) {
        pthread_barrier_wait(&barrier);
        if(*slot != (0x1250a900u ^ i)) faults[id]++;
        slot[16*(id+1)] = (i<<8) | id;
        pthread_barrier_wait(&barrier);
    }
    return NULL;
}
int main(void) {
    alarm(180);
    struct rlimit zero={0,0};
    setrlimit(RLIMIT_CORE,&zero);
    int n=sysconf(_SC_NPROCESSORS_ONLN);
    if(n<1 || n>MAXCPUS || sysconf(_SC_PAGESIZE)!=PAGE) return 2;
    int rw=PROT_READ|PROT_WRITE, flags=MAP_PRIVATE|MAP_ANONYMOUS;
    char *base=mmap(NULL,STRIDE+PAGE,rw,flags,-1,0);
    check(base!=MAP_FAILED,"mmap");
    volatile uint32_t *a=(void *)base,*b=(void *)(base+STRIDE+64);
    *a=1; *b=2;
    for(int i=0;i<16384;i++) { *a+=1; *b+=2; }
    check(*a==16385 && *b==32770,"alternating pages");
    for(int off=1;off<=3;off++) {
        store_word(base+PAGE-off,0xa5112c7fu*off);
        check(load_word(base+PAGE-off)==0xa5112c7fu*off,"unaligned");
    }
    pid_t pid=fork();
    check(pid>=0,"fork");
    if(!pid){ *a=42; *b=84; _exit(*a!=42 || *b!=84); }
    int status;
    check(waitpid(pid,&status,0)==pid && WIFEXITED(status) && !WEXITSTATUS(status) &&
          *a==16385 && *b==32770,"COW");
    char *guard=mmap(NULL,2*PAGE,rw,MAP_SHARED|MAP_ANONYMOUS,-1,0);
    check(guard!=MAP_FAILED,"guard allocation");
    store_word(guard+PAGE-2,0x12345678);
    check(!mprotect(guard+PAGE,PAGE,PROT_READ),"mprotect");
    pid=fork();
    check(pid>=0,"fork guard");
    if(!pid) {
        struct sigaction action={.sa_sigaction=protection_fault, .sa_flags=SA_SIGINFO};
        guard_page=guard+PAGE;
        sigemptyset(&action.sa_mask);
        if(sigaction(SIGSEGV,&action,NULL)) _exit(2);
        store_word(guard+PAGE-2,0x88aabbcc);
        _exit(1);
    }
    check(waitpid(pid,&status,0)==pid && WIFEXITED(status) &&
          WEXITSTATUS(status)==77 && load_word(guard+PAGE-2)==0x12345678,
          "cross-page guard");
    check(!munmap(guard,2*PAGE),"guard release");

    pthread_t threads[MAXCPUS];
    slot=(void *)base;
    check(!pthread_barrier_init(&barrier,NULL,n+1),"barrier");
    for(int i=0;i<n;i++) check(!pthread_create(threads+i,NULL,reader,(void *)(uintptr_t)i),"thread");
    for(int i=1;i<=ROUNDS;i++) {
        check(mmap(base,PAGE,rw,flags|MAP_FIXED,-1,0)==base,"remap");
        check(*slot==0,"anonymous page");
        *slot=0x1250a900u^i;
        pthread_barrier_wait(&barrier);
        pthread_barrier_wait(&barrier);
        for(int j=0;j<n;j++) check(slot[16*(j+1)]==(unsigned)((i<<8)|j),"coherence");
    }
    for(int i=0;i<n;i++) check(!pthread_join(threads[i],NULL) && !faults[i],"TLB shootdown");
    pthread_barrier_destroy(&barrier);
    check(!munmap(base,STRIDE+PAGE),"munmap");
    printf("VM PASS %d CPUs, %d remaps, alias/COW/guard/unaligned/SMP\n",n,ROUNDS);
    return 0;
}
