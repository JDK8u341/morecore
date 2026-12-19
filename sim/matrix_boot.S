/* SPDX-License-Identifier: Apache-2.0
 * Boot the actual RV32 Linux worker kernel on the bare RTL machine.
 * The host preloads one task, two packed inputs and the golden matrix.
 * Only the start, compute and join interval is timed. */
.section .text.boot,"ax"
.globl _start
_start:
    la t0,fail
    csrw stvec,t0
    li s0,0x80800000
    sw zero,64(s0)
    sw zero,128(s0)
    lw s2,8(s0)
    li s1,1
1:  bgeu s1,s2,leader
    mv a0,s1
    la a1,worker
    li a2,0
    li a6,0
    li a7,0x48534d
    ecall
    bnez a0,fail
    addi s1,s1,1
    j 1b
leader:
    li a0,0
worker:
    mv tp,a0
    la t0,fail
    csrw stvec,t0
    li sp,0x84000000
    slli t0,tp,14
    add sp,sp,t0
    slli t0,tp,6
    add sp,sp,t0
    li s0,0x80800000
    lw s2,8(s0)
    li s1,0
    call barrier
    bnez tp,wait_start
    rdtime s3
    li t0,1
    fence rw,w
    sw t0,128(s0)
wait_start:
    lw t0,128(s0)
    beqz t0,wait_start
    fence r,rw
    mv a0,s0
    li a1,0x81000000
    mv a2,tp
    call mc_kernel
    bnez a0,fail
    call barrier
    rdtime s4
    sub s4,s4,s3
    mv a0,tp
    call matrix_check
    bnez a0,fail
    call barrier
    bnez tp,park
    la s5,pass_message
    call puts
    li s6,8
    la s7,hex
2:  srli t0,s4,28
    add t0,t0,s7
    lbu a0,0(t0)
    ecall
    slli s4,s4,4
    addi s6,s6,-1
    bnez s6,2b
    li a0,10
    ecall
    j shutdown
barrier:
    add s1,s1,s2
    li t0,1
    addi t1,s0,64
    amoadd.w.aqrl zero,t0,(t1)
1:  lw t0,0(t1)
    bltu t0,s1,1b
    fence rw,rw
    ret
puts:
    li a7,1
1:  lbu a0,0(s5)
    beqz a0,1f
    ecall
    addi s5,s5,1
    j 1b
1:  ret
fail:
    la s5,fail_message
    call puts
shutdown:
    li a7,8
    ecall
park:
    wfi
    j park
.section .rodata
hex: .ascii "0123456789abcdef"
pass_message: .asciz "MATRIX PASS cycles=0x"
fail_message: .asciz "MATRIX FAIL\n"
