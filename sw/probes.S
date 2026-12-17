/* SPDX-License-Identifier: Apache-2.0
 * Identical page offsets, disjoint physical pages. Hart 0 also streams
 * through a working set larger than one cache set. No private line needs
 * to be recalled for a stream access by another hart.
 */
#ifndef HARTS
#define HARTS 26
#endif
#ifndef REPS
#define REPS 2048
#endif
.section .text.boot,"ax"
.globl _start
_start:
    la t0,fail
    csrw stvec,t0
    li s0,0x80800340
    sw zero,0(s0)
    li s1,1
1:  li t0,HARTS
    bge s1,t0,master
    mv a0,s1
    la a1,worker
    li a2,0
    li a6,0
    li a7,0x48534d
    ecall
    bnez a0,fail
    addi s1,s1,1
    j 1b
master:
    li a0,0
worker:
    la t0,fail
    csrw stvec,t0
    mv tp,a0
    li s0,0x80800340
    li s1,0
    li s2,0x81000000
    slli t0,tp,16
    add s2,s2,t0
#ifdef SPREAD
    slli t0,tp,6
    add s2,s2,t0
#endif
    li s3,0x9e3779b9
    li s4,REPS
    mv s5,s2
    sw s5,0(s2)
    call barrier
    rdtime s6
    beqz tp,stream
    /* Each worker repeatedly reads and writes its own cache line. */
1:
    .rept 8
    lw t0,0(s2)
    add t1,s5,s3
    bne t0,s5,fail
    sw t1,0(s2)
    mv s5,t1
    .endr
    addi s4,s4,-1
    bnez s4,1b
    lw t0,0(s2)
    bne t0,s5,fail
    j finish
stream:
    /* Keep pressure on the snoop ports while the other harts run. */
    li s7,0x1000
    add s8,s2,s7
    add s9,s8,s7
    add s10,s9,s7
    li s4,(REPS+7)/8
1:  lw a2,0(s8)
    lw a3,0(s9)
    lw a4,0(s10)
    addi s4,s4,-1
    bnez s4,1b
finish:
    call barrier
    bnez tp,park
    rdtime s7
    sub s7,s7,s6
    la a1,msg
    call puts
    li s1,8
1:  srli a0,s7,28
    li t1,10
    bltu a0,t1,2f
    addi a0,a0,39
2:  addi a0,a0,48
    li a7,1
    ecall
    slli s7,s7,4
    addi s1,s1,-1
    bnez s1,1b
    la a1,pass
    call puts
    j shutdown
barrier:
    addi s1,s1,HARTS
    li t0,1
    amoadd.w.aqrl zero,t0,(s0)
1:  lw t1,0(s0)
    bltu t1,s1,1b
    fence rw,rw
    ret
puts:
    li a7,1
1:  lbu a0,0(a1)
    beqz a0,2f
    ecall
    addi a1,a1,1
    j 1b
2:  ret
fail:
    la a1,error
    call puts
shutdown:
    li a7,8
    ecall
park:
    wfi
    j park
.section .rodata
msg:   .asciz "PROBE cycles=0x"
pass:  .asciz " PASS\n"
error: .asciz "PROBE FAIL\n"
