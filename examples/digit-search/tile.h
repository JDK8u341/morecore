// SPDX-License-Identifier: Apache-2.0
// Four queries by four candidates. Each 32-bit product contributes two
// terms to the upper half. All lanes are bounded by the data loader.
#ifndef MC_CHUNK
#define MC_CHUNK 6
#endif
enum { G4=(G+3)/4, Q4=(Q+3)/4, K=D/2 };
struct tile { uint32_t v[4*K]; };
static struct tile candidates[G4] __attribute__((aligned(4096)));
static struct tile query[Q4] __attribute__((aligned(4096)));
static uint32_t gscore[G4*4];
static uint32_t qscore[Q4*4];

static void tile_pack(int start, int count) {
    for (int i=0; i<count; ++i) {
        const uint8_t *x=data[start+i].x;
        struct tile *t=start ? &query[i>>2] : &candidates[i>>2];
        unsigned norm=0;
        for (int k=0; k<K; ++k) {
            unsigned a=x[2*k], b=x[2*k+1];
            norm+=a*a+b*b;
            t->v[4*k+(i&3)]=start ? b+(a<<16) : a+(b<<16);
        }
        // Values are reduced modulo 2^32. No multiply affects the index.
        if (start) qscore[i]=norm<<16;
        else gscore[i]=((norm+(kernel==QUERY ? 16384U : 0))<<16)+i;
    }
    // Padded pixels are zero-initialized, so their dot product is zero.
    // The largest biased score is 32768, the largest distance 16384.
    if (!start) for (int i=count; i<4*G4; ++i) gscore[i]=(49151U<<16)+i;
}

static inline __attribute__((always_inline))
void dots(const uint32_t *a, const uint32_t *b, uint32_t *z) {
#if defined(__riscv_mul) && __riscv_xlen==32 && defined(__OPTIMIZE__)
    // Execute the same ordinary MUL sequence on every MoreCore 0.1.0 hart.
    // Avoid a load-use stall by interleaving independent accumulators.
#define ROW(x,y,z,w,next) \
    "mul t5,t4,t0\nmul t6,t4,t1\nmul ra,t4,t2\n" \
    "add " #x "," #x ",t5\nmul t5,t4,t3\n" next \
    "add " #y "," #y ",t6\nadd " #z "," #z ",ra\nadd " #w "," #w ",t5\n"
    const uint32_t *end=a+4*K;
    __asm__ volatile(
        "li s0,0\nli s1,0\nli s2,0\nli s3,0\n"
        "li s4,0\nli s5,0\nli s6,0\nli s7,0\n"
        "li s8,0\nli s9,0\nli s10,0\nli s11,0\n"
        "li a4,0\nli a5,0\nli a6,0\nli a7,0\n"
        "1:\nlw t4,0(%0)\nlw t0,0(%1)\nlw t1,4(%1)\nlw t2,8(%1)\nlw t3,12(%1)\n"
        ROW(s0,s1,s2,s3,"lw t4,4(%0)\n")
        ROW(s4,s5,s6,s7,"lw t4,8(%0)\n")
        ROW(s8,s9,s10,s11,"lw t4,12(%0)\n")
        ROW(a4,a5,a6,a7,"addi %0,%0,16\n")
        "addi %1,%1,16\nbne %0,%3,1b\n"
        "sw s0,0(%2)\nsw s1,4(%2)\nsw s2,8(%2)\nsw s3,12(%2)\n"
        "sw s4,16(%2)\nsw s5,20(%2)\nsw s6,24(%2)\nsw s7,28(%2)\n"
        "sw s8,32(%2)\nsw s9,36(%2)\nsw s10,40(%2)\nsw s11,44(%2)\n"
        "sw a4,48(%2)\nsw a5,52(%2)\nsw a6,56(%2)\nsw a7,60(%2)\n"
        : "+&r"(a),"+&r"(b) : "r"(z),"r"(end)
        : "s0","s1","s2","s3","s4","s5","s6","s7","s8","s9","s10","s11",
          "a4","a5","a6","a7","t0","t1","t2","t3","t4","t5","t6","ra","memory");
#undef ROW
#else
    memset(z,0,16*sizeof(*z));
    for (int k=0; k<K; ++k)
        for (int i=0; i<4; ++i)
            for (int j=0; j<4; ++j) z[4*i+j]+=a[4*k+i]*b[4*k+j];
#endif
}

static inline uint32_t smaller(uint32_t x, uint32_t y) { return x<y ? x:y; }

// A worker owns all candidates for its queries. A group occupies 512 B in
// L1D. Stream the same candidates through L2 for all harts, without a
// second reduction over the gallery. The common query norm is added once.
// 0 <= norm(g) - 2 dot(g,q) + 16384 <= 32768 for the validated inputs.
// Use a sentinel above the entire interval, including all-zero queries.
static void query_partition(int id) {
    unsigned groups=(queries+3)/4;
    unsigned lo=groups*id/threads, hi=groups*(id+1)/threads;
    for (unsigned first=lo; first<hi; first+=MC_CHUNK) {
        unsigned end=first+MC_CHUNK;
        if (end>hi) end=hi;
        uint32_t best[4*MC_CHUNK] __attribute__((aligned(64)));
        for (unsigned i=0; i<4*(end-first); ++i) best[i]=UINT32_MAX;
        for (unsigned j=0; j<G4; ++j) {
            const uint32_t *v=gscore+4*j;
            for (unsigned i=first; i<end; ++i) {
                uint32_t temp[16] __attribute__((aligned(64)));
                dots(query[i].v,candidates[j].v,temp);
                for (unsigned r=0; r<4; ++r) {
                    const uint32_t *t=temp+4*r;
                    uint32_t m=smaller(v[0]-((t[0]&0xffff0000U)<<1),
                                       v[1]-((t[1]&0xffff0000U)<<1));
                    uint32_t w=smaller(v[2]-((t[2]&0xffff0000U)<<1),
                                       v[3]-((t[3]&0xffff0000U)<<1));
                    unsigned slot=4*(i-first)+r;
                    best[slot]=smaller(best[slot],smaller(m,w));
                }
            }
        }
        for (unsigned i=first*4; i<end*4 && i<(unsigned)queries; ++i)
            result[i]=best[i-first*4]+qscore[i]-(16384U<<16);
    }
}

static void tiled(int id) {
    uint32_t *best=local[id];
    int lo=G4*id/threads, hi=G4*(id+1)/threads;
    int groups=(queries+3)/4;
    for (int first=0;first<groups;first+=MC_CHUNK) {
        int end=first+MC_CHUNK;
        if (end>groups) end=groups;
        for (int i=4*first; i<4*end; ++i) best[i]=UINT32_MAX;
        for (int j=lo; j<hi; ++j) {
            const uint32_t *v=gscore+4*j;
            for (int i=first; i<end; ++i) {
                uint32_t temp[16] __attribute__((aligned(64)));
                dots(query[i].v,candidates[j].v,temp);
                for (int r=0; r<4; ++r) {
                    const uint32_t *t=temp+4*r;
                    unsigned n=qscore[4*i+r];
                    uint32_t m=smaller(v[0]+n-((t[0]&0xffff0000U)<<1),
                                       v[1]+n-((t[1]&0xffff0000U)<<1));
                    uint32_t w=smaller(v[2]+n-((t[2]&0xffff0000U)<<1),
                                       v[3]+n-((t[3]&0xffff0000U)<<1));
                    best[4*i+r]=smaller(best[4*i+r],smaller(m,w));
                }
            }
        }
    }
}
