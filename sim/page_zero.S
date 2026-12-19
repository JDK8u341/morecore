/* SPDX-License-Identifier: Apache-2.0
 * S-mode page clear, including private dirty copies, a reservation,
 * congruent L2 victims, and a cold page with nonzero backing DDR. */
#ifndef HARTS
#define HARTS 2
#endif
.section .text.boot,"ax"
.globl _start
_start:
    la t0,failed
    csrw stvec,t0
    li s0,0x80900000
    sw zero,0(s0)
    li s1,1
start_hart:
    mv a0,s1
    la a1,worker
    li a2,0
    li a6,0
    li a7,0x48534d
    ecall
    bnez a0,failed
    addi s1,s1,1
    li t0,HARTS
    bltu s1,t0,start_hart
    li a0,0
worker:
    mv tp,a0
    la t0,failed
    csrw stvec,t0
    /* A header probe and a result on every hart. Exercise back-to-back
     * ALU, DOT16 and MUL with immediate data dependencies. */
    li a7,0x09004d43
    li a6,3
    ecall
    bnez a0,failed
    andi a1,a1,1
#ifdef MC_STANDARD
    bnez a1,failed
    li t0,0x08008001
    li t1,-17
    mul t2,t0,t1
    li t3,0x77f77fef
    bne t2,t3,failed
    div t2,t2,t1
    li t3,-118394638
    bne t2,t3,failed
#else
    beqz a1,failed
    li t0,0x80008000
    .insn r 0x0b,0,0,t0,t0,t0
    addi t0,t0,5
    li t1,0x0003fff9
    .insn r 0x0b,0,0,t1,t0,t1
    mul t2,t1,t1
    li t3,-98339
    bne t3,t1,failed
    mul t4,t3,t3
    bne t2,t4,failed
#endif
    li s0,0x80900000
    li s1,0
    li s2,0x81800000
    li s3,4096
    add s3,s3,s2
    li s4,0x09004d43
    li s5,HARTS*64
    slli s6,tp,6
    add s6,s6,s2
    li s7,0x10000
    li s8,0x81850000
    mv t1,s6
dirty:
    addi t2,t1,64
1:  sw t1,0(t1)
    addi t1,t1,4
    bne t1,t2,1b
    add t1,t1,s5
    addi t1,t1,-64
    bltu t1,s3,dirty
    call barrier
    bnez tp,released
    sw s2,-4(s2)
    sw s3,0(s3)
    mv a7,s4
    li a6,2
    li a0,0
    li a1,0
    ecall
    bnez a0,failed
    li t0,4096
    bne a1,t0,failed
    li a6,1
    addi a0,s2,64
    li a1,0
    ecall
    li t0,-3
    bne a0,t0,failed
    lr.w t1,(s2)
    bne t1,s2,failed
    call clear
    sc.w t0,s2,(s2)
    beqz t0,failed
    lw t0,-4(s2)
    bne t0,s2,failed
    lw t0,0(s3)
    bne t0,s3,failed
released:
    call barrier
    mv t1,s6
again:
    addi t2,t1,64
1:  lw t0,0(t1)
    bnez t0,failed
    addi t1,t1,4
    bne t1,t2,1b
    add t1,t1,s5
    addi t1,t1,-64
    bltu t1,s3,again
    call barrier
    bnez tp,park
    mv s9,s2
seed:
    mv t1,s9
    li t2,4096
    add t2,t1,t2
1:  sw t1,0(t1)
    addi t1,t1,4
    bne t1,t2,1b
    add s9,s9,s7
    bne s9,s8,seed
    call clear
    /* Force every zero line out of L2, then observe DDR again. */
    add s9,s2,s7
verify:
    mv t1,s9
    li t2,4096
    add t2,t1,t2
1:  lw t0,0(t1)
    bne t0,t1,failed
    addi t1,t1,4
    bne t1,t2,1b
    add s9,s9,s7
    bne s9,s8,verify
    mv t1,s2
1:  lw t0,0(t1)
    bnez t0,failed
    addi t1,t1,4
    bne t1,s3,1b
    la s0,success
    j puts
clear:
    mv a7,s4
    li a6,1
    mv a0,s2
    li a1,0
    ecall
    bnez a0,failed
    ret
barrier:
    addi s1,s1,HARTS
    li t0,1
    amoadd.w.aqrl zero,t0,(s0)
1:  lw t1,0(s0)
    bltu t1,s1,1b
    fence rw,rw
    ret
failed:
    la s0,failure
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
success: .asciz "PAGE ZERO ALL PASS\n"
failure: .asciz "PAGE ZERO FAIL\n"
