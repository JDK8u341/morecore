/* SPDX-License-Identifier: Apache-2.0
 * Each hart writes two dirty lines in the same L1 and L2 set. Even
 * harts fetch the odd harts' lines before the odd harts can read back.
 * Both the local victim and the remote owner must be preserved.
 */
#ifndef HARTS
#define HARTS 2
#endif
#ifndef ROUNDS
#define ROUNDS 64
#endif
.section .text.boot,"ax"
.globl _start
_start:
    la t0,fail
    csrw stvec,t0
    li s0,0x80800040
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
    li s0,0x80800040
    li s1,0                   /* cumulative barrier target */
    li s2,0x81000000
    slli t0,tp,18
    add s2,s2,t0
    xori t0,tp,1
    li t1,HARTS
    bltu t0,t1,1f
    li t0,0                   /* odd count, extra reader */
1:  li s3,0x81000000
    slli t0,t0,18
    add s3,s3,t0
    li s4,0x20000
    li s5,0x9e3779b9
    li s6,0x421f8c35
    li s7,ROUNDS
    andi s8,tp,1
round:
    add s6,s6,s5
    mv a1,s2
    call store_line
    add a1,s2,s4
    call store_line
    call barrier
    bnez s8,1f
    mv a1,s3
    call check_line
    add a1,s3,s4
    call check_line
1:  call barrier
    beqz s8,1f
    mv a1,s3
    call check_line
    add a1,s3,s4
    call check_line
1:  /* Also verify the original data after the ownership changes. */
    mv a1,s2
    call check_line
    add a1,s2,s4
    call check_line
    call barrier
    addi s7,s7,-1
    bnez s7,round
    bnez tp,park
    la s0,pass_msg
    j puts
store_line:
    addi a2,a1,64
1:  xor t0,a1,s6
    sw t0,0(a1)
    addi a1,a1,4
    bne a1,a2,1b
    ret
check_line:
    addi a2,a1,64
1:  xor t0,a1,s6
    lw t1,0(a1)
    bne t0,t1,fail
    addi a1,a1,4
    bne a1,a2,1b
    ret
barrier:
    addi s1,s1,HARTS
    li t0,1
    amoadd.w.aqrl zero,t0,(s0)
1:  lw t1,0(s0)
    bltu t1,s1,1b
    fence rw,rw
    ret
fail:
    la s0,fail_msg
puts:
    li a7,1
1:  lbu a0,0(s0)
    beqz a0,shutdown
    ecall
    addi s0,s0,1
    j 1b
shutdown:
    li a7,8
    ecall
park:
    wfi
    j park
.section .rodata
pass_msg: .asciz "RECALL ALL PASS\n"
fail_msg: .asciz "RECALL FAIL\n"
