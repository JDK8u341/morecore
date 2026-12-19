/* SPDX-License-Identifier: Apache-2.0
 * Exercise three absent-to-present Sv32 mappings per hart, including
 * fault restart without a local SFENCE. The handler leaves PTEs dirty
 * in L1. The walker must see them coherently and must not cache faults.
 */
#ifndef HARTS
#define HARTS 2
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
    li a7,0x09004d43
    li a6,4
    ecall
    bnez a0,fail
    andi a1,a1,3
    li t0,3
    bne a1,t0,fail
    li s0,0x80100000
    li s1,0x80200000
    li s2,0x80300000
    slli t0,tp,12
    add s1,s1,t0
    add s2,s2,t0
    /* Map the program and both levels of page tables by identity. */
    li t0,0x200000cf
    addi t1,s1,1024
    sw t0,1024(t1)
    srli t0,s2,2
    ori t0,t0,1
    sw t0,1024(s1)
    sw zero,0(s2)
    sw zero,4(s2)
    sw zero,8(s2)
    /* Every hart gets a different physical page. */
    li s3,0x20400000
    slli t0,tp,10
    add s3,s3,t0
    srli t0,s1,12
    li t1,0x80000000
    or t0,t0,t1
    sfence.vma
    csrw satp,t0
    sfence.vma
    la t0,new_pte
    csrw stvec,t0
    li s4,0x40000000
    li s5,13
    ori s6,s3,3
    li s7,0
    lw t0,0(s4)
    bnez t0,fail
    lw t0,0(s2)
    andi t0,t0,0xc0
    li t1,0x40
    bne t0,t1,fail
    li s4,0x40001000
    addi s2,s2,4
    li s5,15
    ori s6,s3,7
    li t0,0x02a00513
    sw t0,0(s4)
    li t0,0x00008067
    sw t0,4(s4)
    lw t0,0(s2)
    andi t0,t0,0xc0
    li t1,0xc0
    bne t0,t1,fail
    fence.i
    li s4,0x40002000
    addi s2,s2,4
    li s5,12
    ori s6,s3,0x0b
    jalr s4
    li t0,42
    bne a0,t0,fail
    li t0,3
    bne s7,t0,fail
    li t0,1
    amoadd.w.aqrl zero,t0,(s0)
    bnez tp,park
    li t0,HARTS
1:  lw t1,0(s0)
    bne t1,t0,1b
    la s0,pass_msg
    j puts
new_pte:
    csrr t4,scause
    bne t4,s5,fail
    csrr t4,stval
    bne t4,s4,fail
    lw t4,0(s2)
    bnez t4,fail
    sw s6,0(s2)
    addi s7,s7,1
    /* No SFENCE.VMA until after the first retried access. */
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
pass_msg: .asciz "FIRST PTE PASS\n"
fail_msg: .asciz "FIRST PTE FAIL\n"
