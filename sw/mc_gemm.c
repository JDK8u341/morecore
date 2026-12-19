// SPDX-License-Identifier: Apache-2.0
// Native Linux matrix multiplication on MoreCore RV32IMAFD.
#define _GNU_SOURCE
#include <errno.h>
#include <limits.h>
#include <linux/futex.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <sched.h>
#include <sys/mman.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>
#include "mc_gemm.h"
#include "mc_panel.h"

// Tuning applies only to a private plan. Keep the caller's affinity intact.
enum { MAX_WORKERS = 32, BLOCK = 32, DEPTH = 16, GROUP = 4, PACKERS = 4 };
// Bounded iteration budgets. Over-subscribed plans go straight to futex.
enum { BARRIER_SPINS = 4000000, IDLE_SPINS = 1000000 };
typedef _Atomic uint32_t gate;
_Static_assert(ATOMIC_INT_LOCK_FREE == 2 && sizeof(gate) == 4, "need 32-bit futexes");
struct helper {
    pthread_t tid;
    struct mc_gemm *plan;
    unsigned id;
    int cpu;
};
struct mc_gemm {
    unsigned m, k, n, rows, cols, width, depth, workers, started;
    int16_t *packed;
    void *stacks;
    size_t stack_bytes;
    unsigned spin, first_call;
    _Alignas(64) gate unclaimed;
    const int16_t *a, *b;
    uint32_t *c;
    _Alignas(64) gate sequence;
    _Alignas(64) gate arrivals;
    _Alignas(64) gate finished;
    _Alignas(64) gate wave;
    _Alignas(64) struct helper helper[MAX_WORKERS];
};

static unsigned min_u(unsigned a, unsigned b) { return a < b ? a : b; }
static unsigned blocks(unsigned n) { return (n + BLOCK-1) / BLOCK; }

static int valid_dimensions(unsigned m, unsigned k, unsigned n)
{
    return m && k && n && m <= 2048 && k <= 2048 && n <= 2048;
}

unsigned mc_gemm_suggest_workers(unsigned m, unsigned k, unsigned n, unsigned calls)
{
    if (!valid_dimensions(m, k, n) || !calls) return 0;
    cpu_set_t set;
    if (sched_getaffinity(0, sizeof set, &set)) return 1;
    unsigned tiles = blocks(m)*blocks(n);
    unsigned limit = min_u(CPU_COUNT(&set), MAX_WORKERS);
    limit = min_u(limit, m%BLOCK ? tiles : 2*tiles);

    // Estimate costs in units of scalar multiply-adds. On hp26yz2 a
    // thread costs about 4 ms to start and join. Short plans benefit
    // from parallel packing, but only PACKERS helpers can contribute.
    // Interpolate ideal load sharing with the actual half-tile tail.
    // Discount repeat calls for shared-cache bandwidth saturation.
    uint64_t products = (uint64_t)m*k*n;
    uint64_t batch = products*(1 + min_u(calls, 64));
    uint64_t best = UINT64_MAX;
    unsigned choice = 1;
    for (unsigned h = 1; h <= limit; ++h) {
        unsigned tail = tiles%h;
        unsigned halves = 2*(tiles/h);
        if (tail) halves += !(m%BLOCK) && 2*tail <= h ? 1 : 2;
        uint64_t cost = (h == 1 ? 0 : h*180000) + 40*k*(m+n)/min_u(h, PACKERS);
        cost += (3*batch/h + batch*halves/tiles)/10;
        if (cost < best) { best = cost; choice = h; }
    }
    return choice;
}

static void wait_word(gate *word, uint32_t old)
{
    while (atomic_load_explicit(word, memory_order_acquire) == old)
        syscall(SYS_futex, word, FUTEX_WAIT_PRIVATE, old, NULL, NULL, 0);
}

/* The high bit requests a wake. Waiters install it before sleeping,
 * so a release racing the wait cannot be lost. The low 31 bits advance
 * only after all participants have consumed the preceding generation. */
#define WAITING (UINT32_C(1) << 31)

static uint32_t await(gate *word, uint32_t last, unsigned spins)
{
    while (spins--) {
        uint32_t value = atomic_load_explicit(word, memory_order_relaxed);
        if ((value & ~WAITING) != last) {
            atomic_thread_fence(memory_order_acquire);
            return value & ~WAITING;
        }
        if (value & WAITING) break;
    }
    uint32_t old = last;
    if (atomic_compare_exchange_strong_explicit(word, &old, last | WAITING,
                                                memory_order_acq_rel, memory_order_acquire)
        || old == (last | WAITING))
        wait_word(word, last | WAITING);
    return atomic_load_explicit(word, memory_order_acquire) & ~WAITING;
}

static void publish(gate *word, uint32_t generation)
{
    if (atomic_exchange_explicit(word, generation & ~WAITING, memory_order_acq_rel) & WAITING)
        syscall(SYS_futex, word, FUTEX_WAKE_PRIVATE, INT_MAX, NULL, NULL, 0);
}

static void meet(struct mc_gemm *p, unsigned participants)
{
    if (participants < 2) return;
    uint32_t wave = atomic_load_explicit(&p->wave, memory_order_relaxed) & ~WAITING;
    if (atomic_fetch_add_explicit(&p->arrivals, 1, memory_order_acq_rel) + 1 == participants) {
        atomic_store_explicit(&p->arrivals, 0, memory_order_relaxed);
        publish(&p->wave, wave+1);
    } else {
        await(&p->wave, wave, p->spin);
    }
}

/* Each 4 KiB page has 1 KiB of A, 2 KiB for a private output half and
 * 1 KiB of B. The two output halves share the same 32 sets of L1D, one
 * per way. Panels move by one page per depth step to avoid TLB aliases. */
static inline int16_t *inputs(struct mc_gemm *p, unsigned block, unsigned d)
{
    return p->packed + 2048 * (d*p->width + (block+d)%p->width);
}

static void pack(struct mc_gemm *p, unsigned id)
{
    unsigned m = p->m, n = p->n, k = p->k;
    // More concurrent first faults contend for the same page walker.
    // Touch one in-bounds word per 4 KiB span before first writeback.
    unsigned team = min_u(p->workers, PACKERS);
    if (id >= team) return;
    if (p->first_call)
        for (unsigned at = id*1024; at < m*n; at += team*1024) p->c[at] = 0;
    for (unsigned q = id; q < p->width*p->depth; q += team) {
        unsigned d = q / p->width, block = q % p->width;
        unsigned k0 = d*DEPTH, len = min_u(DEPTH, k-k0);
        unsigned start = block*BLOCK;
        int16_t *page = inputs(p, block, d);
        for (unsigned i = start; i < start+BLOCK && i < m; i += 4) {
            int16_t *dst = page + (i-start)*DEPTH;
            const int16_t *src = p->a + i*k + k0;
            if (i+4 <= m) {
                for (unsigned x = 0; x < len; ++x) {
                    dst[4*x] = src[x];
                    dst[4*x+1] = src[x+k];
                    dst[4*x+2] = src[x+2*k];
                    dst[4*x+3] = src[x+3*k];
                }
            } else {
                for (unsigned x = 0; x < len; ++x)
                    for (unsigned r = 0; r < 4; ++r)
                        dst[4*x+r] = i+r < m ? src[x+r*k] : 0;
            }
        }
        // Visit contiguous groups of columns within the same B row.
        // Power-of-two pitches otherwise miss in L1 at every group.
        if (start+BLOCK <= n) {
            int16_t *dst = page + 1536;
            const int16_t *base = p->b + k0*n + start;
            for (unsigned x = 0; x < len; ++x) {
                const int16_t *src = base + x*n;
                for (unsigned y = 0; y < BLOCK; y += 4) {
                    dst[y*DEPTH] = src[y];
                    dst[y*DEPTH+1] = src[y+1];
                    dst[y*DEPTH+2] = src[y+2];
                    dst[y*DEPTH+3] = src[y+3];
                }
                dst += 4;
            }
            continue;
        }
        for (unsigned j = start; j < n; j += 4) {
            int16_t *dst = page + 1536 + (j-start)*DEPTH;
            const int16_t *src = p->b + k0*n + j;
            if (j+4 <= n) {
                for (unsigned x = 0; x < len; ++x) {
                    dst[4*x] = src[x*n];
                    dst[4*x+1] = src[x*n+1];
                    dst[4*x+2] = src[x*n+2];
                    dst[4*x+3] = src[x*n+3];
                }
            } else {
                for (unsigned x = 0; x < len; ++x)
                    for (unsigned r = 0; r < 4; ++r)
                        dst[4*x+r] = j+r < n ? src[x*n+r] : 0;
            }
        }
    }
}

static void tile(struct mc_gemm *p, unsigned id, unsigned i, unsigned j,
                 unsigned offset, unsigned height, unsigned participants)
{
    unsigned rows = min_u(height, p->m-i*BLOCK-offset);
    unsigned cols = min_u(BLOCK, p->n-j*BLOCK);
    uint32_t *scratch = (uint32_t *)p->packed + 2048*id + 256;
    unsigned ai = i, bj = j, width = p->width;
    for (unsigned d = 0; d < p->depth; ++d) {
        // Keep workers near the same input panels while sharing the L2.
        // No periodic rendezvous when not all workers can run at once.
        if (p->spin && !(d & 31)) meet(p, participants);
        unsigned len = min_u(DEPTH, p->k - d*DEPTH);
        const int16_t *a = p->packed + (d*width+ai)*2048 + offset*DEPTH;
        const int16_t *b = p->packed + (d*width+bj)*2048 + 1536;
        if (++ai == width) ai = 0;
        if (++bj == width) bj = 0;
        for (unsigned r = 0; r < rows; r += 4) {
            uint32_t *line = scratch + (r/16)*1024 + (r%16)*32;
            for (unsigned s = 0; s < cols; s += 4) {
                if (!d) panel(a+r*DEPTH, b+s*DEPTH, line+4*s, len, 1, 0);
                else panel(a+r*DEPTH, b+s*DEPTH, line+4*s, len, 0, 0);
            }
        }
    }
    uint32_t *out = p->c + (i*BLOCK+offset)*p->n + j*BLOCK;
    for (unsigned r = 0; r < rows; ++r) {
        const uint32_t *src = scratch + (r/16)*1024 + ((r%16)/4)*128 + (r%4)*4;
        unsigned s = 0;
        for (; s+4 <= cols; s += 4) {
            out[s] = src[4*s]; out[s+1] = src[4*s+1];
            out[s+2] = src[4*s+2]; out[s+3] = src[4*s+3];
        }
        if (s < cols) memcpy(out + s, src + 4*s, (cols-s)*sizeof(*out));
        if (r+1 < rows) out += p->n;
    }
}

static void work(struct mc_gemm *p, unsigned id)
{
    pack(p, id);
    meet(p, p->workers);

    // A short final wave can share its remaining tiles in 16-row halves.
    // Full waves always have the same participants. A worker that finishes
    // early cannot enter the next call until the last wave also completes.
    unsigned total = p->rows*p->cols, tail = total%p->workers;
    unsigned split = !(p->m%BLOCK) && tail*2 <= p->workers ? tail : 0;
    for (unsigned q = id; q < total+split; q += p->workers) {
        int last = q >= total-tail;
        unsigned count = last ? tail+split : p->workers;
        unsigned half = split && last;
        unsigned index = half ? total-tail+id/2 : q;
        unsigned first = index / (GROUP*p->cols) * GROUP;
        unsigned height = min_u(GROUP, p->rows-first);
        unsigned within = index % (GROUP*p->cols);
        tile(p, id, first + within%height, within/height, half ? (id%2)*16 : 0,
             half ? 16 : BLOCK, count);
    }
}

static void bind_helper(struct helper *h)
{
    if (h->cpu < 0) return;
    struct mc_gemm *p = h->plan;
    int current = sched_getcpu();
    // Prefer the placement chosen by Linux if it is still free. A 32-bit
    // mask is used only for a CPU set that fits in a single RV32 word.
    uint32_t mask = atomic_load_explicit(&p->unclaimed, memory_order_relaxed);
    int cpu = h->cpu;
    while (mask) {
        cpu = (unsigned)current < 32 && (mask & (UINT32_C(1)<<current))
              ? current : 31-__builtin_clz(mask);
        if (atomic_compare_exchange_weak_explicit(&p->unclaimed, &mask,
                mask & ~(UINT32_C(1)<<cpu), memory_order_relaxed, memory_order_relaxed))
            break;
    }
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    (void)sched_setaffinity(0, sizeof set, &set);
}

static void *run_helper(void *arg)
{
    struct helper *h = arg;
    struct mc_gemm *p = h->plan;
    bind_helper(h);
    uint32_t last = 0;
    unsigned spins = p->spin;
    for (;;) {
        uint32_t seq = await(&p->sequence, last, spins);
        if (!p->a) return NULL;
        work(p, h->id);
        spins = p->spin ? IDLE_SPINS : 0;
        if (atomic_fetch_sub_explicit(&p->finished, 1, memory_order_acq_rel) == 1)
            syscall(SYS_futex, &p->finished, FUTEX_WAKE_PRIVATE, 1, NULL, NULL, 0);
        last = seq;
    }
}

void mc_gemm_destroy(struct mc_gemm *p)
{
    if (!p) return;
    p->a = NULL;
    publish(&p->sequence, atomic_load_explicit(&p->sequence, memory_order_relaxed)+1);
    for (unsigned i = 0; i < p->started; ++i) pthread_join(p->helper[i].tid, NULL);
    if (p->stacks) munmap(p->stacks, p->stack_bytes);
    free(p->packed);
    free(p);
}

static int helpers(struct mc_gemm *p)
{
    if (p->workers == 1) return 0;
    int cpus[MAX_WORKERS] = {0};
    unsigned allowed = 0;
    int here = sched_getcpu();
    cpu_set_t set;
    if (here >= 0 && !sched_getaffinity(0, sizeof set, &set)) {
        for (int i = CPU_SETSIZE-1; i >= 0 && allowed < p->workers-1; --i)
            if (i != here && CPU_ISSET(i, &set)) cpus[allowed++] = i;
    }
    if (allowed == p->workers-1) {
        p->spin = BARRIER_SPINS;
        if (cpus[0] < 32) {
            uint32_t mask = 0;
            for (unsigned i = 0; i < allowed; ++i) mask |= UINT32_C(1)<<cpus[i];
            atomic_store_explicit(&p->unclaimed, mask, memory_order_relaxed);
        }
    }
    // One mapping, one inaccessible guard page per helper. Use libc's
    // defaults where the page size differs from this board's 4 KiB.
    const size_t stack = 128*1024, guard = 4096, stride = stack+guard;
    if (sysconf(_SC_PAGESIZE) == (long)guard) {
        p->stack_bytes = (p->workers-1)*stride;
        void *mem = mmap(NULL, p->stack_bytes, PROT_READ|PROT_WRITE,
                         MAP_PRIVATE|MAP_ANONYMOUS, -1, 0);
        if (mem != MAP_FAILED) {
            p->stacks = mem;
            for (unsigned i = 0; i < p->workers-1; ++i)
                if (mprotect((char *)mem+i*stride, guard, PROT_NONE)) return errno;
        }
    }
    pthread_attr_t attr;
    int rc = pthread_attr_init(&attr);
    if (rc) return rc;
    for (unsigned i = 0; i < p->workers-1; ++i) {
        struct helper *h = &p->helper[i];
        h->plan = p; h->id = i+1;
        h->cpu = p->spin ? cpus[i] : -1;
        if (p->stacks)
            rc = pthread_attr_setstack(&attr, (char *)p->stacks+i*stride+guard, stack);
        if (!rc) rc = pthread_create(&h->tid, p->stacks ? &attr : NULL, run_helper, h);
        if (rc) break;
        ++p->started;
    }
    pthread_attr_destroy(&attr);
    return rc;
}

int mc_gemm_create(struct mc_gemm **out, unsigned m, unsigned k, unsigned n, unsigned workers)
{
    if (!out || !valid_dimensions(m, k, n) ||
        !workers || workers > MAX_WORKERS) return EINVAL;
    struct mc_gemm *p = NULL;
    int rc = posix_memalign((void **)&p, 64, sizeof(*p));
    if (rc) return rc;
    memset(p, 0, sizeof(*p));
    p->m = m; p->k = k; p->n = n;
    p->rows = blocks(m); p->cols = blocks(n);
    p->width = blocks(m > n ? m : n);
    p->depth = (k+DEPTH-1)/DEPTH;
    p->workers = workers;
    unsigned pages = p->width*p->depth;
    if (pages < 2*workers) pages = 2*workers;
    rc = posix_memalign((void **)&p->packed, 4096, pages*4096);
    if (rc) { free(p); return rc; }
    atomic_init(&p->sequence, 0);
    atomic_init(&p->wave, 0);
    atomic_init(&p->unclaimed, 0);
    p->first_call = 1;
    atomic_init(&p->arrivals, 0);
    atomic_init(&p->finished, 0);
    rc = helpers(p);
    if (rc) { mc_gemm_destroy(p); return rc; }
    *out = p;
    return 0;
}

int mc_gemm_run(struct mc_gemm *p, const int16_t *a, const int16_t *b, uint32_t *c)
{
    if (!p || !a || !b || !c) return EINVAL;
    p->a = a; p->b = b; p->c = c;
    uint32_t seq = atomic_load_explicit(&p->sequence, memory_order_relaxed)+1;
    if (p->workers > 1) {
        atomic_store_explicit(&p->finished, p->workers-1, memory_order_relaxed);
        publish(&p->sequence, seq);
    }
    work(p, 0);
    for (;;) {
        uint32_t count = atomic_load_explicit(&p->finished, memory_order_acquire);
        if (!count) break;
        wait_word(&p->finished, count);
    }
    p->first_call = 0;
    return 0;
}
