/* SPDX-License-Identifier: Apache-2.0
 * Every hart runs in S-mode using a separate Sv32 root. Change both
 * instruction bytes and mappings while preserving unrelated address spaces.
 * The selected tests also run on implementations that over-flush.
 */
#ifndef HARTS
#define HARTS 3
#endif
.section .text.boot,"ax"
.globl _start
_start:
    la t0,fail
    csrw stvec,t0
    li s0,0x80100000
    sw zero,0(s0)
    /* Two code/data superpages, with the function in its own I$ set. */
    li t0,0x80400000
    li t1,11
    sw t1,0(t0)
    li t0,0x80400800
    li t1,0x00b00513
    sw t1,0(t0)
    li t2,0x00008067
    sw t2,4(t0)
    li t0,0x80800000
    li t1,19
    sw t1,0(t0)
    li t0,0x80800800
    li t1,0x01300513
    sw t1,0(t0)
    sw t2,4(t0)
    fence rw,rw
    li s1,1
1:  mv a0,s1
    la a1,worker
    li a2,0
    li a6,0
    li a7,0x48534d
    ecall
    bnez a0,fail
    addi s1,s1,1
    li t0,HARTS
    bltu s1,t0,1b
    li a0,0
worker:
    mv tp,a0
    la t0,fail
    csrw stvec,t0
    li s0,0x80100000
    li s1,0
    li s2,0x40000000
    li s3,0x40000800
    andi s4,tp,1
    li s5,0x52464e43
    li s6,0x80200000
    slli t0,tp,12
    add s6,s6,t0
    li t0,0x201000cf
    sw t0,1024(s6)
    li t1,0x200000cf
    addi t0,s6,1024
    sw t1,1024(t0)
    srli t0,s6,12
    li t1,0x80000000
    or t0,t0,t1
    sfence.vma
    csrw satp,t0
    sfence.vma
    li s7,11
    jalr s3
    bne a0,s7,fail
    lw t0,0(s2)
    bne t0,s7,fail
    call barrier
    bnez tp,after_patch
    /* Write code while all other harts are executing the barrier. */
    li t0,0x00c00513
    sw t0,0(s3)
    fence rw,rw
    li a0,0x55555555
    li a1,1
    li a6,0
    call remote
after_patch:
    call barrier
    beqz s4,skip_odd
    jalr s3
    li t0,12
    bne a0,t0,fail
skip_odd:
    call barrier
    bnez tp,after_all
    li a0,0
    li a1,-1
    li a6,0
    call remote
after_all:
    call barrier
    jalr s3
    li t0,12
    bne a0,t0,fail
    lw t0,0(s2)
    bne t0,s7,fail
    call barrier
    bnez tp,after_map
    /* First change only the roots of odd harts. Base=1 selects them.
     * Alternate the mask and FID to cover ASID zero as well. */
    li s8,1
    call rewrite
    li a0,0x55555555
    li a1,1
    li a6,1
    call remote
after_map:
    call barrier
    beqz s4,even
    li s7,19
    jalr s3
    bne a0,s7,fail
    j check
even:
    jalr s3
    li t0,12
    bne a0,t0,fail
check:
    lw t0,0(s2)
    bne t0,s7,fail
    call barrier
    bnez tp,after_even
    li s8,0
    call rewrite
    li a0,0x55555555
    li a1,0
    li a6,2
    call remote
after_even:
    call barrier
    li s7,19
    jalr s3
    bne a0,s7,fail
    lw t0,0(s2)
    bne t0,s7,fail
    call barrier
    bnez tp,park
    la s0,pass_msg
    j puts
rewrite:
    li t0,0x202000cf
    li t1,HARTS
1:  slli t2,s8,12
    add t2,t2,s6
    sw t0,1024(t2)
    addi s8,s8,2
    bltu s8,t1,1b
    fence rw,rw
    ret
remote:
    mv a2,s2
    li a3,4096
    li a4,0
    mv a7,s5
    ecall
    bnez a0,fail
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
pass_msg: .asciz "MASKED RFENCE PASS\n"
fail_msg: .asciz "MASKED RFENCE FAIL\n"
