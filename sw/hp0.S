/* SPDX-License-Identifier: Apache-2.0 */
/* Standalone two-hart ownership test. PS supplies a deterministic page
 * and updates it only after hart 0 has drained every private cache. */
.section .text.boot,"ax"
.globl _start
_start:
    la t0,fail
    csrw stvec,t0
    li s0,0x9c000000
    li s1,0x09004d43
    li a7,0x10
    li a6,3
    mv a0,s1
    ecall
    beqz a1,fail
    mv a7,s1
    li a6,0
    mv a0,s0
    li a1,64
    ecall
    li t0,-3
    bne a0,t0,fail
    addi a0,s0,64
    li a1,63
    ecall
    bne a0,t0,fail
    addi a0,s0,-64
    li a1,0
    ecall
    bne a0,t0,fail
    li a0,1
    la a1,worker
    li a7,0x48534d
    ecall
    bnez a0,fail
    la t0,flag
1:  lw t1,0(t0)
    beqz t1,1b
    fence rw,rw
    mv a0,s0
    li a1,63
    mv a7,s1
    ecall
    bnez a0,fail

    /* Last word of the contiguous 1 MiB test window. */
    li s4,0x9c100000
    li t0,0x156a34ed
    sw t0,-4(s4)
    addi a0,s4,-64
    li a1,0
    ecall
    bnez a0,fail

    /* Optional 512 MiB profile. Cross the shared-window gap, bit 28
     * of the dense table offset and its very last entry. Evict all
     * four dirty lines with the low-address sweep between the passes. */
    li s5,4096
    add s5,s5,s0
    lw s5,0(s5)
    addi s5,s5,-512
    bnez s5,low_test
    la t0,wide_pages
    li t1,4
wide_fill:
    lw t2,0(t0)
    lw t3,0(t2)
    bnez t3,fail
    sw t2,0(t2)
    addi t0,t0,4
    addi t1,t1,-1
    bnez t1,wide_fill
    fence rw,rw
low_test:
    /* Same cache index as our code, distinct physical bit 28. Exercise
     * both halves of PS translation beats, cache conflicts and evictions
     * of dirty pages whose translation is no longer in the HP0 TLB. */
    li t0,0x90000000
    li t1,0x90100000
    li t2,4096
    li t3,0xd3ac590f
7:  lw t4,0(t0)
    bnez t4,fail
    xor t4,t0,t3
    sw t4,0(t0)
    sw t0,64(t0)
    add t0,t0,t2
    bne t0,t1,7b
    fence rw,rw
    li t0,0x90000000
8:  lw t4,0(t0)
    xor t5,t0,t3
    bne t4,t5,fail
    lw t4,64(t0)
    bne t4,t0,fail
    add t0,t0,t2
    bne t0,t1,8b

    bnez s5,handoff
    la t0,wide_pages
    li t1,4
wide_verify:
    lw t2,0(t0)
    lw t3,0(t2)
    bne t2,t3,fail
    addi t0,t0,4
    addi t1,t1,-1
    bnez t1,wide_verify
    /* On hardware with page clear, exercise the whole last page in
     * the upper PS bank. Older bridges have only synchronization. */
    mv a7,s1
    li a6,2
    li a0,0
    li a1,0
    ecall
    bnez a0,handoff
    li t1,4096
    bne a1,t1,fail
    li s6,0xb3fff000
    li s7,0xb4000000
    sw s6,-4(s7)
    li a6,1
    mv a0,s6
    li a1,0
    ecall
    bnez a0,fail
    mv t0,s6
wide_zero:
    lw t1,0(t0)
    bnez t1,fail
    addi t0,t0,4
    bne t0,s7,wide_zero
    sw s6,0(s6)
handoff:
    li a7,1
    li a0,'#'
    ecall
    li a7,2
2:  ecall
    bltz a0,2b
    li t1,'A'
    bne a0,t1,fail
    mv t0,s0
    li t1,1024
    li t2,0x80ad14e2
3:  lw t3,0(t0)
    xor t4,t0,t2
    bne t3,t4,fail
    addi t0,t0,4
    addi t1,t1,-1
    bnez t1,3b
    la s3,pass_msg
    j puts
.balign 4
wide_pages:
    .word 0x9bfff000,0xa0000000,0xa4000000,0xb3fff000
worker:
    la t0,fail
    csrw stvec,t0
    li t0,0x9c000000
    li t1,1024
    li t2,0x2341abcd
    li t3,0x7528eb15
4:  lw t4,0(t0)
    xor t5,t0,t2
    bne t4,t5,fail
    xor t5,t0,t3
    sw t5,0(t0)
    addi t0,t0,4
    addi t1,t1,-1
    bnez t1,4b
    fence rw,rw
    la t0,flag
    li t1,1
    sw t1,0(t0)
5:  wfi
    j 5b
fail:
    la s3,fail_msg
puts:
    li a7,1
6:  lbu a0,0(s3)
    beqz a0,shutdown
    ecall
    addi s3,s3,1
    j 6b
shutdown:
    li a7,8
    ecall
.section .rodata
pass_msg: .asciz " HP0 PASS\n"
fail_msg: .asciz " HP0 FAIL\n"
.section .data
.balign 64
flag: .word 0
