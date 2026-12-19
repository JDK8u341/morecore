/* SPDX-License-Identifier: Apache-2.0 */
#ifndef MORECORE_GEMM_H
#define MORECORE_GEMM_H
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* PL Linux. One caller per plan. Independent plans may run concurrently.
 * Dense row-major A[m][k], B[k][n], C[m][n], no aliasing. Signed inputs,
 * unsigned results modulo 2^32. No device file, PS service or custom ISA.
 * Functions return zero or an errno value. 1..2048 per axis, 1..32 workers.
 * The calling thread is one worker. Idle helpers park between calls. */
struct mc_gemm;
/* Estimate a team size for the expected number of products on one plan.
 * Returns zero on invalid sizes or a zero call count. No affinity changes. */
unsigned mc_gemm_suggest_workers(unsigned m, unsigned k, unsigned n, unsigned calls);
int mc_gemm_create(struct mc_gemm **out, unsigned m, unsigned k, unsigned n, unsigned workers);
int mc_gemm_run(struct mc_gemm *plan, const int16_t *a, const int16_t *b, uint32_t *c);
void mc_gemm_destroy(struct mc_gemm *plan);

#ifdef __cplusplus
}
#endif
#endif
