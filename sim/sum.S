/* SPDX-License-Identifier: Apache-2.0
 * Alternate supervisor and user-page accesses like the Linux user-copy
 * helpers. Reject stale SUM/MXR permissions after a status change. */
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
    li s0,0x80100000
    sw zero,0(s0)
    li s1,1
1:  li t0,HARTS
    bgeu s1,t0,primary
    mv a0,s1
    la a1,worker
    li a2,0
    li a6,0
    li a7,0x48534d
    ecall
    bnez a0,fail
    addi s1,s1,1
    j 1b
primary:
    li a0,0
worker:
    mv tp,a0
    la t0,fail
    csrw stvec,t0
    li s0,0x80100000
    li s1,0x80200000
    li s2,0x80300000
    slli t0,tp,12
    add s1,s1,t0
    add s2,s2,t0
    li t0,0x200000cf
    addi t1,s1,1024
    sw t0,1024(t1)
    srli t0,s2,2
    ori t0,t0,1
    sw t0,1024(s1)
    li t0,0x20400000
    slli t1,tp,10
    add t0,t0,t1
    ori t1,t0,0xd7
    sw t1,0(s2)
    ori t1,t0,0x59
    sw t1,4(s2)
    li s3,0x40000000
    li s4,0x40001000
    li s5,0x40000
    li s6,0x80000
    li s7,0
    li s8,ROUNDS
    li s9,0x80182000
    slli t1,tp,6
    add s9,s9,t1
    srli t0,s1,12
    li t1,0x80000000
    or t0,t0,t1
    sfence.vma
    csrw satp,t0
    sfence.vma
    sw tp,0(s9)
    csrs sstatus,s5
    sw zero,0(s3)
    csrc sstatus,s5
    /* Timed workload. User-page data is private to the hart. */
loop:
    lw t0,0(s9)
    bne t0,tp,fail
    csrs sstatus,s5
    lw t1,0(s3)
    addi t1,t1,1
    sw t1,0(s3)
    csrc sstatus,s5
    lw t2,0(s9)
    bne t2,tp,fail
    addi s8,s8,-1
    bnez s8,loop
    li t0,ROUNDS
    bne t1,t0,fail
    la t0,blocked
    csrw stvec,t0
    /* Supervisor access to a U page requires SUM even after a hit. */
    li s10,13
    mv s11,s3
    lw t0,0(s3)
    li s10,15
    sw zero,0(s3)
    /* MXR may only add read access while it is actually enabled. */
    csrs sstatus,s5
    csrs sstatus,s6
    lw t1,0(s4)
    li t0,ROUNDS
    bne t1,t0,fail
    csrc sstatus,s6
    li s10,13
    mv s11,s4
    lw t0,0(s4)
    csrs sstatus,s6
    csrc sstatus,s5
    lw t0,0(s4)
    li t1,4
    bne s7,t1,fail
    csrc sstatus,s6
    la t0,fail
    csrw stvec,t0
    li t0,1
    amoadd.w.aqrl zero,t0,(s0)
    bnez tp,park
    li t0,HARTS
1:  lw t1,0(s0)
    bne t1,t0,1b
    la s0,pass_msg
    j puts
blocked:
    csrr t4,scause
    bne t4,s10,fail
    csrr t4,stval
    bne t4,s11,fail
    csrr t4,sepc
    addi t4,t4,4
    csrw sepc,t4
    addi s7,s7,1
    sret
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
pass_msg: .asciz "SUM MXR PASS\n"
fail_msg: .asciz "SUM MXR FAIL\n"
