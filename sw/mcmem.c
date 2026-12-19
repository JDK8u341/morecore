// SPDX-License-Identifier: Apache-2.0
// Stress ordinary Linux pages, without opening any MoreCore device.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include "mc_platform.h"

enum { PAGE = 4096, MIB = 1 << 20, WORDS = PAGE / 4, MAX_HARTS = 32 };
static uint32_t *data;
static unsigned char *tier;
static unsigned pages, workers, operation;
static unsigned char *prior;
static unsigned checking, reused;
static int errors[MAX_HARTS];
static pthread_barrier_t gate;

static void fail(const char *what) { perror(what); exit(1); }

static double wall(void)
{
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) fail("clock_gettime");
    return t.tv_sec + t.tv_nsec * 1e-9;
}

static unsigned memory_available(void)
{
    FILE *f = fopen("/proc/meminfo", "r");
    unsigned k = 0;
    char line[160];
    if (!f) fail("meminfo");
    while (fgets(line, sizeof(line), f))
        if (sscanf(line, "MemAvailable: %u kB", &k) == 1) break;
    fclose(f);
    return k / 1024;
}

static void *exercise(void *arg)
{
    unsigned id = (uintptr_t)arg;
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(id, &set);
    if (sched_setaffinity(0, sizeof(set), &set)) fail("affinity");
    pthread_barrier_wait(&gate);
    for (unsigned p = pages*id/workers; p < pages*(id+1)/workers; ++p) {
        if ((operation==1 || operation==2) && tier[p] != operation) continue;
        uint32_t x = (p * 0x971f928dU) ^ 0xad7ff39bU;
        uint32_t *line = data+p*WORDS;
        if (operation == 3) {
            /* A write fault must allocate a private page. Read faults
             * alone could be satisfied by the global zero page. */
            volatile uint32_t *v = line;
            v[p % WORDS] = 0x39bb1f07U;
        } else if (operation == 4) {
            for (unsigned i=0; i<WORDS; ++i) {
                uint32_t expected = i == p % WORDS ? 0x39bb1f07U : 0;
                if (line[i] != expected) {
                    fprintf(stderr,"stale anonymous data page=%u word=%u\n",p,i);
                    errors[id] = 1;
                    return NULL;
                }
            }
        } else if (!operation) {
            for (unsigned i=0; i<WORDS; ++i) {
                line[i] = x;
                x += 0x9e3779b9U;
            }
        } else {
            for (unsigned i=0; i<WORDS; ++i) {
                if (line[i] != x) {
                    fprintf(stderr, "bad page=%u word=%u expected=%08x got=%08x\n",p,i,x,line[i]);
                    errors[id] = 1;
                    return NULL;
                }
                x += 0x9e3779b9U;
            }
        }
    }
    return NULL;
}

static void run(unsigned op, unsigned count, const char *label)
{
    pthread_t threads[MAX_HARTS];
    if (!count) return;
    operation=op;
    if (pthread_barrier_init(&gate, NULL, workers+1)) exit(1);
    for (unsigned i=0;i<workers;++i)
        if (pthread_create(&threads[i],NULL,exercise,(void *)(uintptr_t)i)) exit(1);
    double t = wall();
    pthread_barrier_wait(&gate);
    for (unsigned i=0;i<workers;++i)
        if (pthread_join(threads[i],NULL) || errors[i]) exit(1);
    t = wall()-t;
    pthread_barrier_destroy(&gate);
    printf("%s %u pages %.3f s %.2f MiB/s\n",label,count,t,count*(double)PAGE/MIB/t);
}

static unsigned locate(void)
{
    uint64_t entries[128];
    int fd = open("/proc/self/pagemap", O_RDONLY);
    if (fd < 0) fail("pagemap");
    off_t start = ((uintptr_t)data / PAGE) * sizeof(*entries);
    unsigned remote=0, high=0;
    for (unsigned p=0;p<pages;p+=128) {
        if (pread(fd,entries,sizeof(entries),start+p*8) != sizeof(entries)) fail("pagemap read");
        for (unsigned i=0;i<128;i++) {
            uint64_t pfn = entries[i] & ((1ULL<<55)-1);
            int upper = pfn >= MC_RAM_HIGH / PAGE;
            /* Never count device mappings, holes or aliases as normal RAM. */
            if (!(entries[i]>>63) || pfn<0x80000 ||
                (pfn>=MC_PL_BASE / PAGE && !upper) ||
                pfn>=MC_RAM_HIGH / PAGE + (MC_RAM_MAX_MIB-MC_RAM_LOW_MIB)*(MIB/PAGE)) {
                fprintf(stderr,"page %u outside normal DDR, missing privileges or swapped\n", p+i);
                exit(1);
            }
            if (prior) {
                unsigned index = (unsigned)pfn - 0x80000;
                unsigned bit = 1U << (index & 7);
                if (checking) {
                    reused += !!(prior[index >> 3] & bit);
                } else {
                    if (prior[index >> 3] & bit) {
                        fputs("alias in writable anonymous allocation\n",stderr);
                        exit(1);
                    }
                    prior[index >> 3] |= bit;
                }
            }
            int ext = pfn >= MC_RAM_BASE / PAGE;
            high += upper;
            tier[p+i] = 1 + ext;
            remote += ext;
        }
    }
    close(fd);
    if (high)
        printf("PS banks low=%u KiB high=%u KiB\n",(remote-high)*4,high*4);
    return remote;
}

int main(int argc, char **argv)
{
    char *end;
    unsigned long n = argc > 1 ? strtoul(argv[1], &end, 10) : 32;
    if (argc > 4 || !n || n > 256 + MC_RAM_MAX_MIB || (argc>1 && *end)) goto usage;
    int stream = argc == 4 && (!strcmp(argv[3],"stream") || !strcmp(argv[3],"stream-zero"));
    int zero = argc == 4 && (!strcmp(argv[3],"zero") || !strcmp(argv[3],"stream-zero"));
    if (argc == 4 && !zero && !stream) goto usage;
    unsigned long h = argc > 2 ? strtoul(argv[2], &end, 10) : 1;
    if (!h || h>MAX_HARTS || h>(unsigned long)sysconf(_SC_NPROCESSORS_ONLN) ||
        (argc>2 && *end)) goto usage;
    workers=h;
    setbuf(stdout,NULL);
    unsigned available = memory_available();
    if (available < n+24) {
        fprintf(stderr,"test requires %lu MiB plus 24 MiB headroom, %u MiB available\n",n,available);
        return 1;
    }
    pages = n*(MIB/PAGE);
    printf("ordinary allocation %lu MiB, %u workers, available %u MiB\n",n,workers,available);
    if (stream || zero) {
        data = mmap(NULL,n*MIB,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0);
        if (data == MAP_FAILED) fail("mmap");
        if (stream && madvise(data,n*MIB,MADV_SEQUENTIAL)) fail("stream");
        if (zero) {
            prior = calloc((0xb4000-0x80000)/8,1);
            if (!prior) fail("page map");
        }
    } else {
        int err = posix_memalign((void **)&data,PAGE,n*MIB);
        if (err) { errno=err; fail("posix_memalign"); }
    }
    tier = calloc(pages,1);
    if (!tier) fail("tags");
    run(0,pages,"first touch + fill");
    unsigned remote=locate();
    printf("resident PL=%u KiB PS=%u KiB\n",(pages-remote)*4,remote*4);
    if (n>256 && !remote) { fputs("memory expansion not exercised\n",stderr); return 1; }
    run(1,pages-remote,"local read + check");
    run(2,remote,"external read + check");
    if (zero) {
        if (madvise(data,n*MIB,MADV_DONTNEED)) fail("discard");
        checking=1;
        run(3,pages,"one write fault per page");
        unsigned second = locate();
        run(4,pages,"anonymous zero check");
        printf("MC zero PASS %u pages reused=%u PL=%u KiB PS=%u KiB\n",
               pages,reused,(pages-second)*4,second*4);
        free(prior);
    }
    free(tier);
    if (stream || zero) munmap(data,n*MIB);
    else free(data);
    printf("MC memory PASS %lu MiB %u verified words\n",n,pages*WORDS);
    return 0;
usage:
    fputs("usage: mcmem [MiB [workers [stream|zero|stream-zero]]]\n",stderr);
    return 2;
}
