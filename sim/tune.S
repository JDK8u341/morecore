/* SPDX-License-Identifier: Apache-2.0
 * Warm, single-hart calibration of the RV32 scheduler.  Take the difference
 * of 24 and 8 trips through the same loop.  The two CSR assists, function
 * calls and console traffic are outside the measured difference. */
.section .text.boot,"ax"
.option norelax
.globl _start
_start:
    la t0, fail
    csrw stvec, t0
    li t0, 0x6000
    csrs sstatus, t0
    li s0, 0x80100000
    li s1, 0x75555555
    li s2, 7
    sw s1, 0(s0)
    sw s2, 4(s0)
    li t0, 0x3fc00000
    fmv.w.x f0, t0
    li t0, 0x40200000
    fmv.w.x f1, t0
    fcvt.d.s f2, f0
    fcvt.d.s f3, f1
    li a7, 1
    .macro sample name, code
    li a2, 3
    call loop_\name
    li a2, 8
    call loop_\name
    mv s3, a3
    li a2, 24
    call loop_\name
    sub a3, a3, s3
    la s4, label_\name
    call report
    j end_\name
    .balign 64
loop_\name:
    rdcycle a4
1:
    .rept 16
    \code
    .endr
    addi a2, a2, -1
    bnez a2, 1b
    rdcycle a3
    sub a3, a3, a4
    ret
    .pushsection .rodata
label_\name: .asciz "\name "
    .popsection
end_\name:
    .endm

    sample alu,       "add t1,t1,s1"
    sample shift_dep, "slli t1,t1,1"
    sample shift_ind, "slli t1,s1,7"
    sample mul_dep,   "mul t1,t1,s2"
    sample mul_ind,   "mul t1,s1,s2"
    sample mulh_dep,  "mulhu t1,t1,s2"
    sample load_ind,  "lw t1,0(s0)"
    sample load_use,  "lw t1,0(s0); add t2,t1,t2"
    sample load_gap1, "lw t1,0(s0); add t3,t3,s2; add t2,t1,t2"
    sample load_gap2, "lw t1,0(s0); add t3,t3,s2; add t4,t4,s2; add t2,t1,t2"
    sample store_use, "sw s1,0(s0); lw t1,0(s0)"
    sample div_small, "divu t1,s2,s1"
    sample div_large, "divu t1,s1,s2"
    sample div_rem,   "divu t1,s1,s2; remu t2,s1,s2"
    sample div_mul,   "divu t1,s1,s2; mul t3,t1,s2; sub t2,s1,t3"
    sample fmove,     "fmv.x.w t1,f0"
    sample fload,     "flw f4,0(s0)"
    sample fadd,      "fadd.s f4,f0,f1"
    sample fmul,      "fmul.s f4,f0,f1"
    sample fmadd,     "fmadd.s f4,f0,f1,f0"
    sample fdiv,      "fdiv.s f4,f0,f1"
    sample fdiv_d,    "fdiv.d f4,f2,f3"
    sample fsqrt,     "fsqrt.s f4,f0"
    sample fsqrt_d,   "fsqrt.d f4,f2"
    li a7, 8
    ecall
fail:
    li a7, 1
    li a0, '!'
    ecall
    li a7, 8
    ecall
report:
    lbu a0, 0(s4)
    beqz a0, hex
    ecall
    addi s4, s4, 1
    j report
hex:
    li t0, 8
1:
    srli a0, a3, 28
    slli a3, a3, 4
    li t1, 10
    bltu a0, t1, 2f
    addi a0, a0, 39
2:
    addi a0, a0, '0'
    ecall
    addi t0, t0, -1
    bnez t0, 1b
    li a0, 10
    ecall
    ret
