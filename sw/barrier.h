#ifndef MORECORE_BARRIER_H
#define MORECORE_BARRIER_H
#include <errno.h>
#include <sys/syscall.h>
#include <unistd.h>
// Process-shared one-shot start barrier. Waiting workers must not keep
// scheduling, evicting cache lines, or consuming service-bus bandwidth.
struct start_barrier {
    unsigned ready;
    unsigned gate;
} __attribute__((aligned(64)));
static inline void arrive(struct start_barrier *b,unsigned participants){
    if(__atomic_add_fetch(&b->ready,1,__ATOMIC_ACQ_REL)==participants) {
        __atomic_store_n(&b->gate,1,__ATOMIC_RELEASE);
        if(syscall(SYS_futex,&b->gate,1 /* FUTEX_WAKE */,participants,NULL,NULL,0)<0)
            _exit(31);
    }else{
        while(!__atomic_load_n(&b->gate,__ATOMIC_ACQUIRE)) {
            if(syscall(SYS_futex,&b->gate,0 /* FUTEX_WAIT */,0,NULL,NULL,0)<0 &&
               errno!=EAGAIN && errno!=EINTR) _exit(32);
        }
    }
}
#endif
