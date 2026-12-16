/* SPDX-License-Identifier: Apache-2.0
 * Exercise speculative call/return prediction, overflow and trap recovery.
 * The timer handler owns a0/a1/a6/a7, t5/t6, s7 and s10 while SIE is set.
 */
#ifndef HARTS
#define HARTS 2
#endif
#ifndef ROUNDS
#define ROUNDS 256
#endif
.section .text.boot,"ax"
.globl _start
_start:
    la t0,fail
    csrw stvec,t0
    li s0,0x80800040
    sw zero,0(s0)
    li s1,1
spawn:
    li t0,HARTS
    bge s1,t0,master
    mv a0,s1
    la a1,worker
    li a2,0
    li a6,0
    li a7,0x48534d
    ecall
    bnez a0,fail
    addi s1,s1,1
    j spawn
master:
    li a0,0
worker:
    mv tp,a0
    slli t0,tp,12
    li s0,0x80800040
    li s3,0x81001000
    add s3,s3,t0
    mv sp,s3
    li s1,0xd72ef68d
    add s1,s1,tp
    li s2,ROUNDS
    li s7,0
    la t0,handler
    csrw stvec,t0
    # Interrupts stay disabled for the fixed-length instret window.
    # One pass tests every low-byte phase. The 260-instruction window
    # and five instructions of loop overhead advance by 265 each time.
    # Memory misses, replays and assists must all retire exactly once.
    li t4,256
    addi t2,sp,-4
    li t3,260
    .option push
    .option norvc
    .option norelax
check_counts:
    rdinstret s5
    addi t0,tp,1
    mul t1,t4,t0
    divu t1,t1,t0
    sw t1,0(t2)
    lw t1,0(t2)
    amoadd.w zero,t0,(t2)
    fence rw,rw
    csrr t1,sscratch
    rdinstreth t1
    .rept 250
    nop
    .endr
end_counts:
    rdinstret s6
    sub s6,s6,s5
    bne s6,t3,count_fail
    addi t4,t4,-1
    bnez t4,check_counts
    .if (end_counts-check_counts)!=1040
    .error "instret window changed"
    .endif
    .option pop
    li t0,32
    csrw sie,t0
    jal ra,arm
    csrsi sstatus,2
round:
    # PRNG selects both recursion depth (1..64) and the initial link.
    slli t0,s1,13
    xor s1,s1,t0
    srli t0,s1,17
    xor s1,s1,t0
    slli t0,s1,5
    xor s1,s1,t0
    andi s4,s1,63
    addi s4,s4,1
    addi t0,s4,1
    mul s5,t0,s4
    srli s5,s5,1
    mv t0,s4
    li s6,0
    bltz s1,other
    jal ra,descend
    j check
other:
    la t1,descend
    jalr ra,t1,0
check:
    bne sp,s3,fail
    bne t0,s4,fail
    bne s6,s5,fail
    addi s2,s2,-1
    bnez s2,round
    csrci sstatus,2
    csrw sie,zero
    beqz s7,fail
    li t0,1
    amoadd.w.aqrl zero,t0,(s0)
    bnez tp,park
    li t0,HARTS
wait_all:
    lw t1,0(s0)
    bne t0,t1,wait_all
    la s0,pass_msg
    j puts

descend:
    beqz t0,leaf
    addi sp,sp,-16
    sw ra,0(sp)
    sw t0,4(sp)
    addi t0,t0,-1
    xor t1,t0,s1
    andi t1,t1,1
    bnez t1,odd
    jal ra,descend
    li t2,0
    j ascend
odd:
    jal ra,descend
    li t2,1
ascend:
    xor t3,t0,s1
    andi t3,t3,1
    bne t2,t3,fail
    lw t1,4(sp)
    addi t0,t0,1
    bne t0,t1,fail
    add s6,s6,t1
    lw ra,0(sp)
    addi sp,sp,16
    ret
leaf:
    ret

.balign 4
handler:
    csrr t5,scause
    li t6,0x80000005
    bne t5,t6,fail
    mv s10,ra
    addi s7,s7,1
    jal ra,arm
    mv ra,s10
    sret
arm:
    # Legacy SBI set_timer, with a full-width deadline.
1:  rdtimeh a1
    rdtime a0
    rdtimeh t6
    bne a1,t6,1b
    li t6,16384
    add a0,a0,t6
    sltu t6,a0,t6
    add a1,a1,t6
    li a7,0
    ecall
    ret
count_fail:
    la s0,count_msg
    j puts
fail:
    csrci sstatus,2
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
pass_msg: .asciz "RETURNS IRQ ALL PASS\n"
count_msg: .asciz "INSTRET FAIL\n"
fail_msg: .asciz "RETURNS IRQ FAIL\n"
