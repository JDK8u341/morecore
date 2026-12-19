// SPDX-License-Identifier: Apache-2.0
// Native PS endpoint. The kernel holds the DMA allocation independently
// of this process. A crashed controller cannot free a live PL buffer.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include "mc_platform.h"
#include "morecore.h"
#if defined(__ARM_NEON) && !defined(MC_PORTABLE_MATRIX)
#include <arm_neon.h>
#endif

struct morecore {
    int fd, session, failed, irq;
    pid_t owner;
    uint8_t *base;
    uint32_t size, offset, bytes, kernel_caps;
};

static void fence(void)
{
#if defined(__arm__) || defined(__aarch64__)
    __asm__ volatile("dmb sy" ::: "memory");
#else
    __sync_synchronize();
#endif
}

static uint32_t observe(struct morecore *c, unsigned off)
{
    uint32_t value=*(volatile uint32_t *)(c->base+off);
    fence();
    return value;
}

static int wait_for(struct morecore *c, unsigned off, uint32_t expected, int seconds)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC,&t);
    int64_t limit=t.tv_sec+seconds;
    unsigned attempts=0;
    while (observe(c,off)!=expected) {
        clock_gettime(CLOCK_MONOTONIC,&t);
        if (t.tv_sec>=limit) { errno=ETIMEDOUT; return -1; }
        if (attempts++<=12) continue;
        if (c->irq && off==MC_WORK_ACK) {
            if (!ioctl(c->fd, MC_ARM_WAIT, &expected) || errno==EINTR) continue;
            if (errno!=EOPNOTSUPP && errno!=ENOTTY) return -1;
            c->irq=0;
        }
        usleep(attempts<100 ? 75 : 500);
    }
    return 0;
}

static int submit(struct morecore *c, const struct mc_task *t, struct mc_completion *r)
{
    if (c->owner!=getpid()) { errno=EPERM; return -1; }
    if (c->failed) { errno=ENOLINK; return -1; }
    uint32_t seq=observe(c,MC_WORK_SEQ)+1;
    memcpy(c->base+MC_WORK_DESC,t,sizeof(*t));
    fence();
    *(volatile uint32_t *)(c->base+MC_WORK_SEQ)=seq;
    fence();
#ifndef MC_QEMU_TEST
    if (ioctl(c->fd,MC_KICK) && errno!=EOPNOTSUPP) goto fail;
#endif
    if (wait_for(c,MC_WORK_ACK,seq,300)) goto fail;
    memcpy(r,c->base+MC_WORK_REPLY,sizeof(*r));
    if (r->error) { errno=(r->error<=4095 ? (int)r->error : EPROTO); return -1; }
    return 0;
fail:
    c->failed=1;
    return -1;
}

static void destroy(struct morecore *c)
{
    int err=errno;
    if (c->base!=MAP_FAILED) munmap(c->base,c->size);
    if (c->fd>=0) close(c->fd);
    if (c->session>=0) close(c->session);
    free(c);
    errno=err;
}

int morecore_open(struct morecore **ctx, uint32_t bytes)
{
    return morecore_open_team(ctx,bytes,0);
}

int morecore_open_team(struct morecore **ctx, uint32_t bytes, unsigned harts)
{
    if (!ctx) { errno=EINVAL; return -1; }
    *ctx=NULL;
    if (harts>32 || !bytes || (bytes&3U) || bytes>(MC_MAX_MIB-1)*MC_MIB) { errno=EINVAL; return -1; }
    struct morecore *c=calloc(1,sizeof(*c));
    if (!c) return -1;
    c->fd=c->session=-1;
    c->base=MAP_FAILED;
    c->owner=getpid();
    off_t pos=0;
#ifdef MC_QEMU_TEST
    c->fd=open("virt.ram",O_RDWR|O_CLOEXEC);
    if (c->fd<0) goto fail;
    c->size=16*MC_MIB;
    pos=MC_PL_BASE-0x80000000U;
#else
    /* Keep platform.sh stop, load and setup out until the final mapping
     * has been released. Independent from the one-controller OFD lock. */
    c->session=open("/run/lock/morecore-platform",O_RDONLY|O_CLOEXEC|O_NOFOLLOW);
    if (c->session<0 || flock(c->session,LOCK_SH|LOCK_NB)) goto fail;
    c->fd=open("/dev/mcps",O_RDWR|O_CLOEXEC);
    if (c->fd<0 || ioctl(c->fd,MC_SIZE,&c->size)) goto fail;
    uint32_t caps;
    if (!ioctl(c->fd,MC_CAPS,&caps))
        c->irq=!!(caps & MC_CAP_FABRIC);
#endif
    struct flock lock={ .l_type=F_WRLCK, .l_whence=SEEK_SET, .l_len=1 };
    if (fcntl(c->fd,F_OFD_SETLK,&lock)) goto fail;
    if (c->size<2*MC_MIB || c->size>MC_MAX_MIB*MC_MIB ||
        bytes>c->size-MC_RESERVED) { errno=EINVAL; goto fail; }
    c->base=mmap(NULL,c->size,PROT_READ|PROT_WRITE,MAP_SHARED,c->fd,pos);
    if (c->base==MAP_FAILED) goto fail;
    if (observe(c,MC_INFO)!=MC_MAGIC) { errno=EPROTO; goto fail; }
    if (wait_for(c,MC_WORK_READY,MC_MAGIC,5) ||
        wait_for(c,MC_WORK_ACK,observe(c,MC_WORK_SEQ),300)) goto fail;
    struct mc_task t={ .op=MC_TASK_OPEN, .bytes=bytes, .harts=harts };
    struct mc_completion r;
    if (submit(c,&t,&r)) goto fail;
    if (r.bytes!=t.bytes || (r.offset&4095) || r.offset<MC_RESERVED ||
        r.offset>c->size-r.bytes) { errno=EPROTO; goto fail; }
    c->offset=r.offset;
    c->bytes=r.bytes;
#ifndef MC_DISABLE_DOT16
    c->kernel_caps=r.kernel_caps;
#endif
    *ctx=c;
    return 0;
fail:
    destroy(c);
    return -1;
}

void *morecore_data(struct morecore *c)
{
    return c && !c->failed && c->owner==getpid() ? c->base+c->offset : NULL;
}

static int dispatch(struct morecore *c, uint32_t op, unsigned harts, unsigned rounds,
                    uint32_t arg0, uint32_t arg1, struct morecore_time *time)
{
    if (!c || !harts || harts>32 || !rounds || rounds>4096) {
        errno=EINVAL; return -1;
    }
    struct mc_task task={op,c->bytes,harts,rounds,arg0,arg1};
    struct mc_completion r;
    if (submit(c,&task,&r)) return -1;
    if (r.bytes!=c->bytes || r.offset!=c->offset) {
        errno=EPROTO; c->failed=1; return -1;
    }
    if (time) {
        time->compute_ns=((uint64_t)r.compute_hi<<32)|r.compute_lo;
        time->release_ns=((uint64_t)r.release_hi<<32)|r.release_lo;
    }
    return 0;
}

int morecore_affine(struct morecore *c, unsigned harts, unsigned rounds,
                    uint32_t multiplier, uint32_t addend, struct morecore_time *time)
{
    return dispatch(c,MC_TASK_AFFINE,harts,rounds,multiplier,addend,time);
}

int morecore_saxpy(struct morecore *c, unsigned harts, unsigned rounds,
                   float alpha, struct morecore_time *time)
{
    uint32_t bits;
    _Static_assert(sizeof(alpha)==sizeof(bits),"32-bit float required");
    if (!c || (c->bytes&7U)) { errno=EINVAL; return -1; }
    memcpy(&bits,&alpha,sizeof(bits));
    return dispatch(c,MC_TASK_SAXPY,harts,rounds,bits,0,time);
}

int morecore_custom(struct morecore *c, uint32_t op, unsigned harts, unsigned rounds,
                    uint32_t arg0, uint32_t arg1, struct morecore_time *time)
{
    if (op<MC_TASK_CUSTOM) { errno=EINVAL; return -1; }
    return dispatch(c,op,harts,rounds,arg0,arg1,time);
}

int morecore_matrix_dot16(const struct morecore *c)
{
    return c && (c->kernel_caps & MC_KERNEL_DOT16);
}

uint32_t morecore_matrix_bytes(unsigned n)
{
    return mc_matrix_batch_bytes(n, 1);
}

uint32_t morecore_matrix_batch_bytes(unsigned n, unsigned count)
{
    return mc_matrix_batch_bytes(n, count);
}

/* Row-major inputs stay in PS memory. Write each four-wide panel
 * consecutively into the write-combined DMA mapping. Every K tail is
 * a multiple of four, even at the edge of a padded tile. */
static void pack_matrix(unsigned n, const int16_t *a, const int16_t *b, int16_t *base, int pair)
{
    unsigned step = MC_MATRIX_K(n);
    for (unsigned k0 = 0; k0 < n; k0 += step) {
        unsigned len = n-k0 < step ? n-k0 : step;
        for (unsigned i = 0; i < n; i += 4) {
            unsigned offset = k0*n + i*len;
            if (MC_MATRIX_TILED(n)) {
                unsigned width = MC_MATRIX_WIDTH(n);
                unsigned page = k0/16*width + (i/32 + k0/16)%width;
                offset = 2048*page + (i%32)*16;
            }
            int16_t *p = base + offset;
            int16_t *q = p + (MC_MATRIX_TILED(n) ? 1536 : n*n);
            for (unsigned k = k0; k < k0+len; k += 4) {
                const int16_t *left = a+i*n+k, *right = b+k*n+i;
#if defined(__ARM_NEON) && !defined(MC_PORTABLE_MATRIX)
                int16x4x4_t t;
                for (unsigned r = 0; r < 4; ++r)
                    t.val[r] = vld1_s16(left+r*n);
                if (pair) {
                    int32x2x4_t words;
                    for (unsigned r = 0; r < 4; ++r)
                        words.val[r] = vreinterpret_s32_s16(t.val[r]);
                    vst4_s32((int32_t *)p, words);
                    for (unsigned r = 0; r < 4; r += 2) {
                        int16x4x2_t rows;
                        rows.val[0] = vld1_s16(right+r*n);
                        rows.val[1] = vld1_s16(right+(r+1)*n);
                        vst2_s16(q+4*r, rows);
                    }
                } else {
                    vst4_s16(p, t);
                    for (unsigned r = 0; r < 4; ++r)
                        vst1_s16(q+4*r, vld1_s16(right+r*n));
                }
#else
                for (unsigned r = 0; r < 4; ++r)
                    for (unsigned s = 0; s < 4; ++s) {
                        unsigned pos = pair ? 8*(r/2)+2*s+r%2 : 4*r+s;
                        p[pos] = left[s*n+r];
                        q[pos] = right[r*n+s];
                    }
#endif
                p += 16;
                q += 16;
            }
        }
    }
}

/* Read one whole, aligned output cache line before switching to the
 * four separate destination rows. The Cortex-A9 stalls if the loads
 * from the write-combined mapping are interleaved with cached stores. */
static inline void unpack_line(const uint32_t *src, uint32_t *dst, unsigned n)
{
#if defined(__arm__) && defined(__ARM_NEON) && !defined(MC_PORTABLE_MATRIX)
    unsigned stride = n*sizeof(*dst);
    __asm__ volatile (
        "vld1.32 {d0-d3}, [%0:128]!\n"
        "vld1.32 {d4-d7}, [%0:128]\n"
        "vst1.32 {d0-d1}, [%1],%2\n"
        "vst1.32 {d2-d3}, [%1],%2\n"
        "vst1.32 {d4-d5}, [%1],%2\n"
        "vst1.32 {d6-d7}, [%1]\n"
        : "+&r"(src), "+&r"(dst) : "r"(stride)
        : "q0", "q1", "q2", "q3", "memory");
#else
    for (unsigned r = 0; r < 4; ++r)
        memcpy(dst+r*n, src+4*r, 4*sizeof(uint32_t));
#endif
}

static void unpack_matrix(unsigned n, const uint32_t *base, uint32_t *out)
{
    for (unsigned i = 0; i < n; i += 4)
        for (unsigned j = 0; j < n; j += 4)
            unpack_line(base + mc_matrix_output(n, i, j), out+i*n+j, n);
}

static uint64_t matrix_ns(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

int morecore_matmul(struct morecore *c, unsigned harts, unsigned n, const int16_t *a,
                    const int16_t *b, uint32_t *out, struct morecore_matrix_time *time)
{
    return morecore_matmul_batch(c, harts, n, 1, a, b, out, time);
}

int morecore_matmul_batch(struct morecore *c, unsigned harts, unsigned n, unsigned count,
                          const int16_t *a, const int16_t *b, uint32_t *out,
                          struct morecore_matrix_time *time)
{
    uint32_t bytes = morecore_matrix_batch_bytes(n, count);
    if (!c || !bytes || c->bytes != bytes || !a || !b || !out || !harts || harts > 32) {
        errno = EINVAL;
        return -1;
    }
    if (c->owner != getpid()) { errno = EPERM; return -1; }
    if (c->failed) { errno = ENOLINK; return -1; }
    unsigned stride = mc_matrix_bytes(n);
    int pair = morecore_matrix_dot16(c);
    unsigned op = pair ? MC_TASK_MATMUL_DOT16 :
                  count == 1 ? MC_TASK_CUSTOM : MC_TASK_MATMUL_BATCH;
    unsigned char *base = morecore_data(c);
    uint64_t start = time ? matrix_ns() : 0;
    for (unsigned j = 0; j < count; ++j)
        pack_matrix(n, a+j*n*n, b+j*n*n, (int16_t *)(base+j*stride), pair);
    uint64_t packed = time ? matrix_ns() : 0;
    struct morecore_time pl;
    if (morecore_custom(c, op, harts, count, n, 0, &pl)) return -1;
    uint64_t received = time ? matrix_ns() : 0;
    for (unsigned j = 0; j < count; ++j)
        unpack_matrix(n, (const uint32_t *)(base+j*stride), out+j*n*n);
    if (time) {
        time->unpack_ns = matrix_ns()-received;
        time->pl = pl;
        time->pack_ns = packed-start;
        time->dispatch_ns = received-packed;
    }
    return 0;
}

int morecore_close(struct morecore *c)
{
    if (!c) { errno=EINVAL; return -1; }
    struct mc_task t={ .op=MC_TASK_CLOSE };
    struct mc_completion r;
    int rc=submit(c,&t,&r);
    destroy(c);
    return rc;
}
