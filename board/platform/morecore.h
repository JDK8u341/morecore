/* SPDX-License-Identifier: Apache-2.0 */
#ifndef MORECORE_ARM_H
#define MORECORE_ARM_H
#include <stdint.h>

/* Trusted ARM application API. One controller per device. Calls return
 * zero on success and -1 with errno on failure. Do not use the data
 * pointer while a task is in flight or after any failed submission.
 * Request a positive multiple of 4 bytes. Page padding is never processed.
 * Serialize calls on a context. A context must not be shared across fork. */
struct morecore;
struct morecore_time {
    uint64_t compute_ns, release_ns;
};
int morecore_open(struct morecore **ctx, uint32_t bytes);
/* Optional warm start for a short series of jobs. harts=0 keeps the
 * ordinary sleeping pool. Individual jobs may still use any team size.
 * Hinted threads may poll local flags for up to ~32 ms after a job,
 * even if the buffer has already been closed and released. */
int morecore_open_team(struct morecore **ctx, uint32_t bytes, unsigned harts);
void *morecore_data(struct morecore *ctx);
int morecore_affine(struct morecore *ctx, unsigned harts, unsigned rounds,
                    uint32_t multiplier, uint32_t addend, struct morecore_time *time);
/* The first half of the buffer holds x, the second holds y (float).
 * Each iteration computes y = fma(alpha, x, y) element-wise. */
int morecore_saxpy(struct morecore *ctx, unsigned harts, unsigned rounds,
                   float alpha, struct morecore_time *time);
/* Custom IDs >= 256 select kernels linked into the trusted PL worker. */
int morecore_custom(struct morecore *ctx, uint32_t op, unsigned harts, unsigned rounds,
                    uint32_t arg0, uint32_t arg1, struct morecore_time *time);
/* Default matrix kernel (custom 256). n=4..1024, multiple of 4.
 * Open a context of exactly morecore_matrix_bytes(n) bytes (0 if invalid).
 * a, b and out are ordinary row-major arrays of n*n elements outside
 * the DMA mapping. Results are the low 32 bits of the signed dot products.
 * Reuse the context across calls; time may be NULL. */
struct morecore_matrix_time {
    struct morecore_time pl;
    uint64_t pack_ns, dispatch_ns, unpack_ns;
};
/* Nonzero if this context negotiated the packed DOT16 implementation. */
int morecore_matrix_dot16(const struct morecore *ctx);
uint32_t morecore_matrix_bytes(unsigned n);
int morecore_matmul(struct morecore *ctx, unsigned harts, unsigned n, const int16_t *a,
                    const int16_t *b, uint32_t *out, struct morecore_matrix_time *time);
/* One submission for count independent matrix products. Each array is
 * the concatenation of count row-major matrices. Both timings and bytes
 * cover the whole batch. Count is 1..4096 and the mapping must fit. */
uint32_t morecore_matrix_batch_bytes(unsigned n, unsigned count);
int morecore_matmul_batch(struct morecore *ctx, unsigned harts, unsigned n, unsigned count,
                          const int16_t *a, const int16_t *b, uint32_t *out,
                          struct morecore_matrix_time *time);
int morecore_close(struct morecore *ctx);
#endif
