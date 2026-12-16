#include "dhry.h"
#include "port.h"

extern int errors;
#ifdef MULRATE
int mulrate(unsigned id);
#elif defined FDRATE
int fdrate(unsigned id);
#endif
extern const uint32_t _start[],_copy_end[];
struct record_time {
    volatile uint64_t begin,end;
    volatile unsigned ready,done,failed;
} __attribute__((aligned(64)));
#define TIMES ((struct record_time *)0x8a000000u)
#define GATE (*(volatile unsigned *)0x8a001000u)
static unsigned me;
static void fence(void) { __asm__ volatile ("fence rw,rw" ::: "memory"); }
static inline uint64_t now(void) {
    uint32_t u,l,q;
    __asm__ volatile ("1: rdtimeh %0\nrdtime %1\nrdtimeh %2\nbne %0,%2,1b"
                       : "=&r"(u),"=&r"(l),"=&r"(q) :: "memory");
    return ((uint64_t)u<<32)|l;
}
static int sbi(unsigned ext,unsigned p,unsigned q){
    register uint32_t a0 asm("a0")=p,a1 asm("a1")=q,a2 asm("a2")=0;
    register uint32_t a6 asm("a6")=0,a7 asm("a7")=ext;
    asm volatile("ecall":"+r"(a0),"+r"(a1):"r"(a2),"r"(a6),"r"(a7):"memory");
    return a0;
}
static void emit(const char *p){while(*p)sbi(1,*p++,0);}
static void hex(uint64_t n){
    for(int i=0;i<16;i++) {
        int c=(n>>60)&15; n<<=4; sbi(1,c<10?'0'+c:'a'+c-10,0);
    }
}
uint64_t bench_begin(void){
    TIMES[me].ready=1;
    fence();
    if(me==0){
        for(unsigned i=1;i<HARTS;i++) while(!TIMES[i].ready) {}
        GATE=1;
    } else while(!GATE) {}
    fence();
    return now();
}
uint64_t bench_end(void){return now();}
int bench_result(uint64_t begin,uint64_t end){
    TIMES[me].begin=begin;
    TIMES[me].end=end;
    TIMES[me].failed=errors || end<=begin;
    fence();
    TIMES[me].done=1;
    return errors;
}
void worker(unsigned id){
    me=id;
    if(!id) {
#ifdef MULRATE
        emit("RV32M MUL independent throughput\n");
#elif defined FDRATE
        emit("RV32FD mixed FMADD.S and FMADD.D\n");
#else
        emit("Dhrystone 2.1 bare\n");
#endif
        GATE=0;
        for(unsigned i=0;i<HARTS;i++){
            TIMES[i].ready=0; TIMES[i].done=0;
        }
        fence();
        for(unsigned i=1;i<HARTS;i++) {
            // medany, no GP relaxation. Each instance uses PC-relative data
            // and a distinct stack, so the benchmark needs no TLS changes.
            volatile uint32_t *dst=(volatile uint32_t *)(0x80000000u+i*0x11000u);
            for(unsigned k=0;k<((uintptr_t)_copy_end-(uintptr_t)_start)/4;k++) dst[k]=_start[k];
            fence();
            if(sbi(0x48534d,i,(uintptr_t)dst)) {
                emit("HSM FAIL\n");sbi(8,0,0);return;
            }
        }
    }
#ifdef MULRATE
    int rc=mulrate(id);
#elif defined FDRATE
    int rc=fdrate(id);
#else
    int rc=dhry(RUNS);
#endif
    if(!TIMES[id].done){TIMES[id].failed=1;TIMES[id].done=1;}
    if(id) return;
    uint64_t lo=~0ull,hi=0,overlap_lo=0,overlap_hi=~0ull;
    for(unsigned i=0;i<HARTS;i++){
        while(!TIMES[i].done) {}
        fence();
        rc|=TIMES[i].failed;
        uint64_t begin=TIMES[i].begin,end=TIMES[i].end;
        if(begin<lo) lo=begin;
        if(begin>overlap_lo) overlap_lo=begin;
        if(end>hi) hi=end;
        if(end<overlap_hi) overlap_hi=end;
    }
    if(overlap_lo>=overlap_hi) rc|=1;
#ifdef MULRATE
    emit(rc?"MULRATE FAIL":"MULRATE PASS");
    emit(" products=0x");hex((uint64_t)RUNS*HARTS*256);
#elif defined FDRATE
    emit(rc?"FDRATE FAIL":"FDRATE PASS");
    emit(" fmadd=0x");hex((uint64_t)RUNS*HARTS*128);
#else
    emit(rc?"DHRY FAIL":"DHRY PASS");
    emit(" iterations=0x");hex((uint64_t)RUNS*HARTS);
#endif
    emit(" cycles=0x");hex(hi-lo);
    emit(" overlap=0x");hex(overlap_hi-overlap_lo);
    emit("\n");
    for(unsigned i=0;i<HARTS;i++){
        emit("hart ");hex(i);emit(" ");hex(TIMES[i].begin);emit(" ");hex(TIMES[i].end);emit("\n");
    }
    sbi(8,0,0);
}
