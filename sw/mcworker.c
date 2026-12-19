// SPDX-License-Identifier: Apache-2.0
// MoreCore OS native compute endpoint. The PS owns command production.
// Keep one pool of pinned threads while applications submit new jobs.
#define _GNU_SOURCE
#include <errno.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <pthread.h>
#include <limits.h>
#include <linux/futex.h>
#include <stdatomic.h>
#include <sys/syscall.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include "mc_platform.h"

/* Each bit is one hart's outstanding job. Publish the whole descriptor
 * before setting any bits. A fetch-and-clear chain transfers all outputs
 * to the last finisher, which wakes the sole dispatcher. Waiters never
 * have to serialize through a shared userspace mutex. */
static unsigned created=1, online;
static _Alignas(64) _Atomic uint32_t pending;
static _Alignas(64) _Atomic uint32_t ready;
static _Alignas(64) _Atomic uint32_t done;
/* An optional PS team hint overlaps worker wakeup with input packing.
 * Only the pinned dispatcher changes these two words. */
static _Alignas(64) _Atomic uint32_t interested;
static _Atomic uint32_t session;
_Static_assert(sizeof(pending)==4 && ATOMIC_INT_LOCK_FREE==2, "32-bit futex words");
static struct mc_task current;
static uint32_t *data;
static uint32_t logical;
static int worker_errors[32];
/* Optional application entry point. Only statically linked kernels are
 * callable. A command never supplies a function pointer or a filename. */
extern int mc_kernel(const struct mc_task *, void *, unsigned) __attribute__((weak));
extern unsigned mc_kernel_init(unsigned features) __attribute__((weak));
static struct mc_buffer buffer;
static int storage = -1, affinity_errors[32];

static uint64_t ns(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

static void transform(unsigned id, const struct mc_task *t)
{
    unsigned words=t->bytes/4;
    unsigned lines=(words+15)/16;
    unsigned begin=(lines*id/t->harts)*16, end=(lines*(id+1)/t->harts)*16;
    if (end>words) end=words;
    const uint32_t m=t->multiplier, b=t->addend;
    /* Four independent accumulators hide multiply latency. No sharing
     * at cache-line boundaries and no intermediate traffic to the PS. */
    unsigned i=begin;
    for (; i+4<=end; i+=4) {
        uint32_t x=data[i], y=data[i+1], z=data[i+2], w=data[i+3];
        for (unsigned r=0; r<t->rounds; ++r) {
            x=m*x+b; y=m*y+b; z=m*z+b; w=m*w+b;
        }
        data[i]=x; data[i+1]=y; data[i+2]=z; data[i+3]=w;
    }
    for (;i<end;i++) {
        uint32_t x=data[i];
        for (unsigned r=0;r<t->rounds;r++) x=m*x+b;
        data[i]=x;
    }
}

static void saxpy(unsigned id, const struct mc_task *t)
{
    unsigned n=t->bytes/8, skip=n%16, lines=(skip+n+15)/16;
    unsigned first=lines*id/t->harts*16, last=lines*(id+1)/t->harts*16;
    if (last<=skip) return;
    unsigned i=first>skip ? first-skip : 0, end=last-skip;
    if (end>n) end=n;
    const float *restrict x=(const float *)data;
    float *restrict y=(float *)data+n, a;
    memcpy(&a,&t->multiplier,sizeof(a));
    for (;i+4<=end;i+=4) {
        float s0=y[i], s1=y[i+1], s2=y[i+2], s3=y[i+3];
        const float x0=x[i], x1=x[i+1], x2=x[i+2], x3=x[i+3];
        for (unsigned r=0;r<t->rounds;r++) {
            s0=__builtin_fmaf(a,x0,s0); s1=__builtin_fmaf(a,x1,s1);
            s2=__builtin_fmaf(a,x2,s2); s3=__builtin_fmaf(a,x3,s3);
        }
        y[i]=s0; y[i+1]=s1; y[i+2]=s2; y[i+3]=s3;
    }
    for (;i<end;i++) {
        float v=y[i];
        for (unsigned r=0;r<t->rounds;r++) v=__builtin_fmaf(a,x[i],v);
        y[i]=v;
    }
}

/* Linux FUTEX_WAIT_BITSET checks the observed value atomically before
 * sleeping. This also covers a new submission arriving before the worker
 * has returned to its wait loop, without polling or a generation wrap. */
static void sleep_on(_Atomic uint32_t *word, uint32_t value, uint32_t bits)
{
    if (syscall(SYS_futex, word, FUTEX_WAIT_BITSET_PRIVATE, value, NULL, NULL, bits) &&
        errno!=EAGAIN && errno!=EINTR) {
        perror("FUTEX_WAIT_BITSET");
        exit(1);
    }
}

static void notify(_Atomic uint32_t *word, uint32_t bits)
{
    if (syscall(SYS_futex, word, FUTEX_WAKE_BITSET_PRIVATE, INT_MAX, NULL, NULL, bits)<0) {
        perror("FUTEX_WAKE_BITSET");
        exit(1);
    }
}

static void wait_value(_Atomic uint32_t *word, uint32_t expected)
{
    uint32_t v;
    while ((v=atomic_load_explicit(word,memory_order_acquire))!=expected)
        sleep_on(word,v,UINT32_MAX);
}

static void compute(unsigned id)
{
    int err=0;
    if (current.op==MC_TASK_AFFINE) transform(id,&current);
    else if (current.op==MC_TASK_SAXPY) saxpy(id,&current);
    else err=mc_kernel(&current,data,id);
    worker_errors[id]=err;
}

/* Poll only for the next work bit, with a short wall-time budget.
 * An abandoned descriptor cannot keep the PL busy. This is only a hint:
 * execute always publishes and wakes through the normal futex protocol. */
static uint32_t ticks_per_ms;

static void timer_init(void)
{
#ifdef __riscv
    int fd=open("/proc/device-tree/cpus/timebase-frequency",O_RDONLY|O_CLOEXEC);
    if (fd>=0) {
        uint32_t hz;
        if (read(fd,&hz,sizeof(hz)) == sizeof(hz))
            ticks_per_ms=ntohl(hz)/1000;
        close(fd);
    }
#endif
}

static inline uint32_t tick(void)
{
#ifdef __riscv
    if (ticks_per_ms) {
        uint32_t value;
        __asm__ volatile ("rdtime %0" : "=r"(value) :: "memory");
        return value;
    }
#endif
    return (uint32_t)ns();
}

static void brief_poll(_Atomic uint32_t *event, uint32_t bit, unsigned ms)
{
    uint32_t budget=(ticks_per_ms ? ticks_per_ms : 1000000U)*ms;
    uint32_t begin=tick();
    do {
        for (unsigned i=0; i<16384; ++i)
            if (atomic_load_explicit(event, memory_order_relaxed) & bit)
                return;
    } while ((atomic_load_explicit(&interested, memory_order_relaxed) & bit) &&
             (uint32_t)(tick()-begin) < budget);
}

static void *thread(void *arg)
{
    unsigned id=(uintptr_t)arg;
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(id,&set);
    if (sched_setaffinity(0,sizeof(set),&set)) affinity_errors[id]=errno;
    uint32_t bit=1U<<id;
    atomic_fetch_add_explicit(&ready,1,memory_order_acq_rel);
    notify(&ready,UINT32_MAX);
    uint32_t seen=0;
    int completed=0;
    for (;;) {
        uint32_t mask;
        while (!((mask=atomic_load_explicit(&pending,memory_order_acquire)) & bit)) {
            uint32_t ticket=atomic_load_explicit(&session,memory_order_acquire);
            if (completed || ticket!=seen) {
                completed=0;
                seen=ticket;
                if (atomic_load_explicit(&interested,memory_order_relaxed) & bit) {
                    brief_poll(&pending,bit,32);
                    continue;
                }
            }
            sleep_on(&pending,mask,bit);
        }
        compute(id);
        completed=1;
        if (atomic_fetch_and_explicit(&pending,~bit,memory_order_acq_rel)==bit) {
            atomic_store_explicit(&done,1,memory_order_release);
            notify(&done,UINT32_MAX);
        }
    }
    return NULL;
}

static int prepare(unsigned harts)
{
    if (!harts || harts>32 || harts>online) return EINVAL;
    while (created<harts) {
        pthread_t th;
        int rc=pthread_create(&th,NULL,thread,(void *)(uintptr_t)created);
        if (rc) return rc;
        ++created;
    }
    wait_value(&ready,created-1);
    for (unsigned i=0;i<harts;i++)
        if (affinity_errors[i]) return affinity_errors[i];
    return 0;
}

static uint32_t team_mask(unsigned harts)
{
    return (UINT32_MAX>>(32-harts)) & ~1U;
}

static int execute(const struct mc_task *t, struct mc_completion *out)
{
    if (!data || t->bytes != logical || !t->harts || t->harts>32 ||
        t->harts>online || !t->rounds ||
        t->rounds>4096 || (t->op==MC_TASK_SAXPY && (t->bytes&7))) return EINVAL;
    if (t->op!=MC_TASK_AFFINE && t->op!=MC_TASK_SAXPY &&
        (t->op<MC_TASK_CUSTOM || !mc_kernel)) return EOPNOTSUPP;
    int rc=prepare(t->harts);
    if (rc) return rc;
    current=*t;
    uint32_t mask=team_mask(t->harts);
    uint64_t start=ns();
    if (mask) {
        atomic_store_explicit(&done,0,memory_order_relaxed);
        atomic_store_explicit(&pending,mask,memory_order_release);
        notify(&pending,mask);
    }
    /* No extra thread or futex round trip for a one-hart task. */
    compute(0);
    if (mask) {
        if (atomic_load_explicit(&interested,memory_order_relaxed) & 1U)
            brief_poll(&done,1,2);
        wait_value(&done,1);
    }
    uint64_t end=ns(), compute=end-start;
    struct mc_range r = { .bytes=buffer.bytes };
    if (ioctl(storage,MC_SYNC,&r)) return errno;
    uint64_t release=ns()-end;
    out->compute_lo=compute; out->compute_hi=compute>>32;
    out->release_lo=release; out->release_hi=release>>32;
    for (unsigned i=0;i<t->harts;i++)
        if (worker_errors[i]) return worker_errors[i];
    return 0;
}

static void release(void)
{
    if (data) munmap(data,buffer.bytes);
    if (storage>=0) close(storage);
    data=NULL;
    storage=-1;
    logical=0;
    buffer=(struct mc_buffer){0};
}

static int allocate(uint32_t bytes, unsigned harts)
{
    if (harts>online || !bytes || (bytes&3) || bytes>(MC_MAX_MIB-1)*MC_MIB) return EINVAL;
    /* A new session reclaims the prior allocation if the ARM application
     * exited without CLOSE. No other PS client holds its kernel lock. */
    /* A no-hint caller opts out even during another team's tail. */
    if (harts<2) atomic_store_explicit(&interested,0,memory_order_relaxed);
    release();
    storage=open("/dev/mcshm",O_RDWR|O_CLOEXEC);
    if (storage<0) return errno;
    buffer.bytes=bytes;
    if (ioctl(storage,MC_ALLOC,&buffer)) goto fail;
    data=mmap(NULL,bytes,PROT_READ|PROT_WRITE,MAP_SHARED,storage,0);
    if (data!=MAP_FAILED) {
        logical=bytes;
        if (harts>1) {
            int err=prepare(harts);
            if (err) { release(); return err; }
        }
        return 0;
    }
    data=NULL;
fail:;
    int err=errno;
    release();
    return err;
}

int main(void)
{
    /* musl counts CPUs allowed by the caller's current affinity. Record
     * the full set before binding this dispatcher to the first hart. */
    long n=sysconf(_SC_NPROCESSORS_ONLN);
    if(n<1 || n>32) return 1;
    online=n;
    timer_init();
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(0,&set);
    if (sched_setaffinity(0,sizeof(set),&set)) { perror("dispatcher affinity"); return 1; }
    int control=open("/dev/mcshm",O_RDWR|O_CLOEXEC);
    if (control<0) { perror("mcshm"); return 1; }
    unsigned caps=0;
    if (mc_kernel_init) {
        struct mc_stats stats;
        caps=mc_kernel_init(ioctl(control,MC_STATS,&stats) ? 0 : stats.features);
    }
    for (;;) {
        struct mc_task t;
        struct mc_completion result={0};
        if (ioctl(control,MC_WAIT,&t)) {
            if (errno==EINTR) continue;
            perror("MC_WAIT");
            break;
        }
        switch (t.op) {
        case MC_TASK_OPEN:
            result.error=allocate(t.bytes,t.harts);
            result.kernel_caps=caps;
            break;
        case MC_TASK_CLOSE: release(); break;
        default: result.error=execute(&t,&result); break;
        }
        result.bytes=logical;
        result.offset=buffer.offset;
        if (ioctl(control,MC_COMPLETE,&result)) { perror("MC_COMPLETE"); break; }
        /* Publish the mapping first. Packing can overlap the wakeups.
         * CLOSE frees the entire mapping immediately, but lets the
         * current bounded poll finish. A nearby new team can reuse
         * those threads. Pollers never retain data or a descriptor and
         * closing a session never renews the time budget. */
        if (t.op==MC_TASK_OPEN && !result.error && t.harts>1) {
            uint32_t mask=team_mask(t.harts);
            atomic_store_explicit(&interested,mask|1U,memory_order_relaxed);
            atomic_fetch_add_explicit(&session,1,memory_order_release);
            notify(&pending,mask);
        }
    }
    release();
    close(control);
    return 1;
}
