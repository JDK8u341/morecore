// SPDX-License-Identifier: Apache-2.0
// Check first touch, COW and address reuse using only PL Linux and tmpfs.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

enum { PAGE = 4096, PAGES = 512, WORDS = PAGE / 4, ROUNDS = 12, LIMIT = 32 };
static const size_t bytes = PAGE * PAGES;
static pthread_barrier_t rendezvous;
static unsigned workers;
static volatile uint32_t *view;
static _Atomic(uint32_t *) guard_addr;
_Static_assert(ATOMIC_POINTER_LOCK_FREE == 2, "signal handler needs lock-free pointers");
enum { GUARD_HIT = 77 };

// Accept only a permissions fault at the exact protected word. An unhandled
// SIGSEGV makes Linux dump registers to the console on every successful test.
static void guard_hit(int sig, siginfo_t *info, void *context)
{
    (void)context;
    _exit(sig == SIGSEGV && info->si_code == SEGV_ACCERR &&
          info->si_addr == atomic_load_explicit(&guard_addr, memory_order_relaxed)
          ? GUARD_HIT : 2);
}

static void check(int ok, const char *what)
{
    if (!ok) {
        fprintf(stderr, "PTE FAIL %s (errno=%d)\n", what, errno);
        exit(1);
    }
}

static uint64_t stamp(void)
{
    struct timespec ts;
    check(clock_gettime(CLOCK_MONOTONIC, &ts) == 0, "monotonic clock");
    return (uint64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

static uint32_t signature(unsigned bank, unsigned page)
{
    return (bank ? 0x934da840U : 0x31c78509U) ^ (page * 0x9e3779b9U);
}

static void *read_mapping(void *arg)
{
    unsigned cpu = (unsigned)(uintptr_t)arg;
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    check(sched_setaffinity(0, sizeof set, &set) == 0, "reader affinity");
    for (unsigned r = 0; r < ROUNDS; ++r) {
        pthread_barrier_wait(&rendezvous);
        // Every hart sees the same first page and a disjoint stripe of
        // the remaining range. Pages change at the very same virtual address.
        check(view[0] == signature(r & 1, 0), "shared first page");
        for (unsigned i = cpu; i < PAGES; i += workers)
            check(view[i*WORDS] == signature(r & 1, i), "file remap");
        pthread_barrier_wait(&rendezvous);
    }
    return NULL;
}

int main(void)
{
    struct rlimit zero = {0, 0};
    pthread_t threads[LIMIT];
    int rw = PROT_READ | PROT_WRITE;
    char path[] = "/tmp/ptecheck.XXXXXX";
    uint64_t start = stamp(), t, anon, cow, remap;
    alarm(240);
    check(setrlimit(RLIMIT_CORE, &zero) == 0, "core limit");
    workers = sysconf(_SC_NPROCESSORS_ONLN);
    check(workers >= 1 && workers <= LIMIT && sysconf(_SC_PAGESIZE) == PAGE, "topology");
    uint32_t *p = mmap(NULL, bytes, rw, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    check(p != MAP_FAILED, "anonymous mmap");
    view = p;
    t = stamp();
    for (unsigned i = 0; i < PAGES; ++i) {
        if (i & 1) check(view[i*WORDS] == 0, "read-only zero page");
        view[i*WORDS] = signature(0, i);
        check(view[(i+1)*WORDS-1] == 0, "first write zero fill");
    }
    anon = stamp() - t;
    t = stamp();
    pid_t pid = fork();
    check(pid >= 0, "fork");
    if (!pid) {
        for (unsigned i = 0; i < PAGES; ++i) {
            if (view[i*WORDS] != signature(0, i)) _exit(1);
            view[i*WORDS] = signature(1, i);
            if (view[i*WORDS] != signature(1, i)) _exit(2);
        }
        _exit(0);
    }
    int status;
    check(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0, "child COW");
    for (unsigned i = 0; i < PAGES; ++i)
        check(view[i*WORDS] == signature(0, i), "parent isolation");
    cow = stamp() - t;
    // Include a small and a large range in the protection tests.
    for (unsigned n = 2; n <= 128; n *= 8) {
        check(!mprotect(p, PAGE*n, PROT_READ), "remove write permission");
        pid = fork();
        check(pid >= 0, "fork guard");
        if (!pid) {
            struct sigaction sa = {.sa_sigaction = guard_hit, .sa_flags = SA_SIGINFO};
            atomic_store_explicit(&guard_addr, p + (n-1)*WORDS, memory_order_relaxed);
            if (sigemptyset(&sa.sa_mask) || sigaction(SIGSEGV, &sa, NULL)) _exit(3);
            view[(n-1)*WORDS] = 0;
            _exit(1);
        }
        check(waitpid(pid, &status, 0) == pid && WIFEXITED(status) &&
              WEXITSTATUS(status) == GUARD_HIT, "guard write");
        check(!mprotect(p, PAGE*n, rw), "restore write permission");
        view[(n-1)*WORDS] = signature(1, n-1);
        check(view[(n-1)*WORDS] == signature(1, n-1), "restored write");
    }
    int fd = mkstemp(path);
    check(fd >= 0 && !unlink(path) && !ftruncate(fd, bytes*2), "temporary file");
    uint32_t *file = mmap(NULL, bytes*2, rw, MAP_SHARED, fd, 0);
    check(file != MAP_FAILED, "shared mmap");
    for (unsigned bank = 0; bank < 2; ++bank)
        for (unsigned i = 0; i < PAGES; ++i)
            file[(bank*PAGES+i)*WORDS] = signature(bank, i);
    check(!munmap(file, bytes*2), "unmap writer");
    check(!pthread_barrier_init(&rendezvous, NULL, workers+1), "barrier");
    for (unsigned i = 0; i < workers; ++i)
        check(!pthread_create(&threads[i], NULL, read_mapping, (void *)(uintptr_t)i), "reader thread");
    t = stamp();
    for (unsigned r = 0; r < ROUNDS; ++r) {
        check(mmap(p, bytes, PROT_READ, MAP_PRIVATE | MAP_FIXED, fd, (r&1)*bytes) == p, "fixed mmap");
        pthread_barrier_wait(&rendezvous);
        pthread_barrier_wait(&rendezvous);
    }
    remap = stamp() - t;
    for (unsigned i = 0; i < workers; ++i)
        check(!pthread_join(threads[i], NULL), "join");
    check(!pthread_barrier_destroy(&rendezvous) && !munmap(p, bytes) && !close(fd), "cleanup");
    printf("PTE PASS %u CPUs pages=%d rounds=%d anon_us=%" PRIu64 " cow_us=%" PRIu64
           " remap_us=%" PRIu64 " total_us=%" PRIu64 "\n",
           workers, PAGES, ROUNDS, anon, cow, remap, stamp() - start);
    return 0;
}
