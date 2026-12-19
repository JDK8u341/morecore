/* SPDX-License-Identifier: Apache-2.0
 * Warm an instruction line, then replace it through dirty D-cache.
 * Repeatedly exercise all sixteen LOAD offsets with LR.W. */
.section .text.boot,"ax"
.globl _start
_start:
    la t0,failed
    csrw stvec,t0
    la s0, code
    jalr ra, s0, 0
    li t0,1
    bne a0,t0,failed
    li s1,2
    li s2,64
    la s3, table
loop:
    fence.i
    jalr ra, s0, 0
    addi t0,a0,1
    bne t0,s1,failed
    slli t0,s1,20
    ori t0,t0,19
    ori t0,t0,1280
    sw t0,0(s0)
    fence.i
    jalr ra, s0, 0
    bne a0,s1,failed
    li t1,0
1:  add t2,s3,t1
    lr.w.aq t3,(t2)
    bne t3,t1,failed
    addi t1,t1,4
    bltu t1,s2,1b
    addi s1,s1,1
    bltu s1,s2,loop
    la s4,pass
    j puts
failed:
    la s4,fail
puts:
    li a7,1
1:  lbu a0,0(s4)
    beqz a0,2f
    ecall
    addi s4,s4,1
    j 1b
2:  li a7,8
    ecall
    j 2b
.balign 64
code:
    addi a0,zero,1
    ret
.balign 64
table:
    .word 0,4,8,12,16,20,24,28,32,36,40,44,48,52,56,60
pass:
    .asciz "CODE SYNC PASS\n"
fail:
    .asciz "CODE SYNC FAIL\n"
