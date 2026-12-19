/* SPDX-License-Identifier: Apache-2.0
 * I-cache stress. Equal work at every concurrency. Run under Sv32 with
 * a 16 KiB sequence of ordinary instructions and a tiny data footprint.
 * No external host calls between the barriers. */
#ifndef HARTS
#define HARTS 26
#endif
#ifndef LAPS
#define LAPS 104
#endif
#ifndef LINES
#define LINES 256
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
    li s1,0
    li s2,0x80200000
    slli t0,tp,12
    add s2,s2,t0
    li t0,0x200000cf
    addi t1,s2,1024
    sw t0,1024(t1)
    srli t0,s2,12
    li t1,0x80000000
    or t0,t0,t1
    sfence.vma
    csrw satp,t0
    sfence.vma
    mv s3,tp
    li s4,LAPS
    li s5,0
    li s6,0
    li s7,0
    li s8,0
    li s9,0
    call barrier
again:
    call code
    addi s9,s9,1
    addi s3,s3,HARTS
    bltu s3,s4,again
    li t0,LINES*4
    mul t0,t0,s9
    bne s5,t0,fail
    bne s6,t0,fail
    bne s7,t0,fail
    bne s8,t0,fail
    call barrier
    bnez tp,park
    la s0,pass_msg
    j puts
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
.balign 4096
code:
#ifdef ALTERNATE
    /* Pair hot sites a page apart. A third address uses the same low
     * eleven bits in the replacement check below. Keep distinct results
     * at every site, so that a hit in the wrong way is observable. */
    li a2,LINES*4
    j site_a
.balign 4096
site_a:
    addi s5,s5,1
    addi s7,s7,1
    j site_b
    .balign 2048
site_c:
    bnez a2,fail
    ret
    .balign 4096
site_b:
    addi s6,s6,1
    addi s8,s8,1
    addi a2,a2,-1
    bnez a2,site_a
    j site_c
#else
    .rept LINES*4
        addi s5,s5,1
        addi s6,s6,1
        addi s7,s7,1
        addi s8,s8,1
    .endr
    ret
#endif
.section .rodata
pass_msg: .asciz "FRONTEND PASS\n"
fail_msg: .asciz "FRONTEND FAIL\n"
