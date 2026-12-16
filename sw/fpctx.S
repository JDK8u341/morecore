// Keep independent single, double and FCSR values live across sched_yield.
// All arguments are integers. Only caller-saved FP registers are used.
.text
.balign 4
.globl fpctx
.type fpctx,@function
fpctx:
    mv t6,a0
    fmv.w.x f0,a0
    fcvt.d.wu f31,a0
    andi t5,a0,3
    slli t5,t5,5
    ori t5,t5,8
    fscsr t5
    li a7,124
    ecall
    bnez a0,.Lbad
    frcsr t0
    bne t5,t0,.Lbad
    fmv.x.w t1,f0
    bne t1,t6,.Lbad
    fcvt.wu.d t2,f31,rtz
    bne t2,t6,.Lbad
    fscsr zero

    // sqrt(2) must round to nearest and accrue inexact.
    addi sp,sp,-16
    li t1,2
    fcvt.d.w f2,t1
    fsqrt.d f3,f2,rne
    fsd f3,0(sp)
    lw t0,0(sp)
    lw t1,4(sp)
    fld f4,0(sp)
    addi sp,sp,16
    li t2,0x667f3bcd
    bne t0,t2,.Lbad
    li t2,0x3ff6a09e
    bne t1,t2,.Lbad
    feq.d t2,f4,f3
    beqz t2,.Lbad
    frflags t1
    li t2,1
    bne t1,t2,.Lbad

    // Exact fused result -(2^-46). A non-fused multiply and add gives 0.
    li t1,0x3f800001
    li t2,0x3f7ffffe
    li t3,0xbf800000
    fmv.w.x f5,t1
    fmv.w.x f6,t2
    fmv.w.x f7,t3
    fmadd.s f28,f5,f6,f7,rne
    fmv.x.w t0,f28
    li t1,0xa8800000
    bne t0,t1,.Lbad
    fscsr zero
    li a0,0
    ret
.Lbad:
    fscsr zero
    li a0,1
    ret
.size fpctx,.-fpctx
