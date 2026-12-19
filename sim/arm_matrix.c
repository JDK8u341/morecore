// SPDX-License-Identifier: Apache-2.0
// Check the native client layout without requiring the FPGA or a kernel module.
#include "../board/platform/libmorecore.c"
#include <assert.h>
#include <stdio.h>

#ifdef NDEBUG
#error "These tests require assertions"
#endif

static void roundtrip(unsigned n, int pair)
{
    unsigned bytes = morecore_matrix_bytes(n), width = (n+31)/32;
    assert(bytes == (n > 160 ? 8192*width*width : 8*n*n));
    int16_t *a = malloc(n*n*2), *b = malloc(n*n*2), *packed = NULL;
    uint32_t *out = malloc(n*n*4);
    assert(!posix_memalign((void **)&packed, 64, bytes));
    assert(a && b && out);
    for (unsigned i = 0; i < n*n; ++i) {
        a[i] = (int16_t)((i ^ (i>>12))*3+36);
        b[i] = (int16_t)((i ^ (i>>8))*9+83);
    }
    memset(packed, 0xad, bytes);
    pack_matrix(n, a, b, packed, pair);
    for (unsigned i = 0; i < n; ++i)
        for (unsigned k = 0; k < n; ++k) {
            unsigned x = (i/4*n+k)*4+i%4;
            if (n > 160) {
                unsigned page = k/16*width+(i/32+k/16)%width;
                x = page*2048 + (i%32/4*16+k%16)*4 + i%4;
            }
            if (pair) x = x/8*8 + 2*(i%4) + k%2;
            assert(packed[x] == a[i*n+k]);
            assert(packed[x+(n>160 ? 1536 : n*n)] == b[k*n+i]);
        }
    uint32_t *view = (uint32_t *)packed;
    for (unsigned i = 0; i < n; ++i)
        for (unsigned j = 0; j < n; ++j) {
            unsigned line = i/4*(n/4)+j/4;
            if (n > 160) {
                unsigned page = (i/32*width+j/32)*2 + i%32/16;
                line = page*64 + 16 + (i%16/4)*8+j%32/4;
            } else {
                line += n*n/16;
            }
            unsigned slot = line*16 + i%4*4+j%4;
            assert(view[slot] == 0xadadadadU);
            view[slot] = i*n+j;
        }
    unpack_matrix(n, view, out);
    for (unsigned i = 0; i < n*n; ++i) assert(out[i] == i);
    free(packed);
    free(a);
    free(b);
    free(out);
}

int main(void)
{
    for (unsigned n = 0; n <= 1028; ++n) {
        if (!n || n%4 || n>1024) assert(!morecore_matrix_bytes(n));
        else {
            roundtrip(n, 0);
            roundtrip(n, 1);
        }
    }
    assert(!morecore_matrix_bytes(UINT32_MAX));
    assert(morecore_matrix_batch_bytes(4, 4096) == 4096*128);
    assert(morecore_matrix_batch_bytes(1024, 7) == 56*MC_MIB);
    assert(!morecore_matrix_batch_bytes(1024, 8));
    assert(!morecore_matrix_batch_bytes(4, 4097));
    assert(!morecore_matrix_batch_bytes(4, 0));
    assert(!morecore_matrix_batch_bytes(4, UINT32_MAX));
    assert(!morecore_matrix_batch_bytes(UINT32_MAX, 1));
    struct morecore c = { .owner = getpid(), .bytes = 128 };
    int16_t input[16] = {0};
    uint32_t out[16];
    assert(morecore_matmul(NULL, 1, 4, input, input, out, NULL) < 0 && errno == EINVAL);
    assert(morecore_matmul(&c, 1, 4, NULL, input, out, NULL) < 0 && errno == EINVAL);
    assert(morecore_matmul(&c, 1, 4, input, input, NULL, NULL) < 0 && errno == EINVAL);
    assert(morecore_matmul(&c, 1, 8, input, input, out, NULL) < 0 && errno == EINVAL);
    assert(morecore_matmul(&c, 0, 4, input, input, out, NULL) < 0 && errno == EINVAL);
    assert(morecore_matmul_batch(&c, 1, 4, 2, input, input, out, NULL) < 0 && errno == EINVAL);
    assert(morecore_matmul_batch(&c, 1, 4, 0, input, input, out, NULL) < 0 && errno == EINVAL);
    c.owner = 0;
    assert(morecore_matmul(&c, 1, 4, input, input, out, NULL) < 0 && errno == EPERM);
    c.owner = getpid();
    c.failed = 1;
    assert(morecore_matmul(&c, 1, 4, input, input, out, NULL) < 0 && errno == ENOLINK);
    puts("PS matrix layouts PASS: every multiple of four through 1024, invalid sizes and contexts");
    return 0;
}
