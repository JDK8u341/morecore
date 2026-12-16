// SPDX-License-Identifier: Apache-2.0
// Two 128 KiB-separated VAs alias the same L1 DTLB index. The test
// exercises RW upgrades, alternating loads/stores, PTE A/D updates and a
// subsequent remap. The data lines use different cache indices.
.section .text.boot,"ax"
.globl _start
_start:
    la t0,bad
    csrw stvec,t0
    li s0,0x80010000
    li s1,0x80011000
    li t0,0x800
    add t0,s0,t0
    li t1,0x200000cf
    sw t1,0(t0)             // 4 MiB identity mapping at 0x80000000
    li t1,0x20004401
    sw t1,1024(s0)          // second-level table at 0x80011000
    li t1,0x20008007
    sw t1,8(s1)             // 0x40002000 -> 0x80020000
    li t1,0x20008407
    sw t1,136(s1)           // 0x40022000 -> 0x80021000
    li s2,0x40002000
    li s3,0x40022040
    li t0,0x80020000
    sw zero,0(t0)
    li t0,0x80021040
    sw zero,0(t0)
    sw zero,-64(t0)
    li t0,0x80080010
    csrw satp,t0
    sfence.vma
    lw t0,0(s2)
    bnez t0,bad
    lw t0,0(s3)
    bnez t0,bad
    li t1,1
    sw t1,0(s2)
    li t1,2
    sw t1,0(s3)
    li s4,4096
    rdtime s5
1:  lw t0,0(s2)
    lw t1,0(s3)
    addi t0,t0,1
    addi t1,t1,2
    sw t0,0(s2)
    sw t1,0(s3)
    addi s4,s4,-1
    bnez s4,1b
    rdtime s6
    sub s6,s6,s5
    lw t0,0(s2)
    li t1,4097
    bne t0,t1,bad
    lw t0,0(s3)
    li t1,8194
    bne t0,t1,bad
    lw t0,8(s1)
    li t1,0x200080c7
    bne t0,t1,bad
    lw t0,136(s1)
    li t1,0x200084c7
    bne t0,t1,bad
    sw t1,8(s1)
    sfence.vma s2,zero
    lw t0,0(s2)
    bnez t0,bad
    lw t0,64(s2)
    li t1,8194
    bne t0,t1,bad
    // Branch across a 512 MiB region boundary in both directions.
    // First write executable bytes into two distinct, cached pages.
    li t0,0x80010a00
    li t1,0x20004801
    sw t1,-4(t0)         // 0x9fc00000 root table slot
    li t1,0x20004c01
    sw t1,0(t0)          // 0xa0000000 root table slot
    li t0,0x80013000
    li t1,0x2000c0cb
    sw t1,-4(t0)         // 0x9ffff000 -> 0x80030000
    li t1,0x2000c4cb
    sw t1,0(t0)          // 0xa0000000 -> 0x80031000
    sfence.vma
    li t0,0x80030ff0
    la t1,cross_lo
    la t2,cross_end
6:  lw t3,0(t1)
    sw t3,0(t0)
    addi t0,t0,4
    addi t1,t1,4
    bltu t1,t2,6b
    fence.i
    li s7,1024
    li s8,0
    li t0,0x9ffffff0
    jalr ra,0(t0)
    bnez s7,bad
    li t1,3072
    bne s8,t1,bad
    la s0,branch_ok
    call print
    la s0,pass
    call print
    li s4,8
2:  srli a0,s6,28
    slli s6,s6,4
    addi a0,a0,48
    li t0,58
    bltu a0,t0,3f
    addi a0,a0,39
3:  li a7,1
    ecall
    addi s4,s4,-1
    bnez s4,2b
    la s0,newline
    j finish
bad:
    la s0,fail
finish:
    call print
    li a7,8
    ecall
    j finish
print:
    li a7,1
4:  lbu a0,0(s0)
    beqz a0,5f
    ecall
    addi s0,s0,1
    j 4b
5:  ret
// Copied intact to 0x9ffffff0. Keep the second half at +16.
.option push
.option norvc
.option norelax
cross_lo:
    addi s8,s8,1
    beq zero,zero,cross_hi
    li s7,-1
    ret
cross_hi:
    addi s8,s8,2
    addi s7,s7,-1
    bnez s7,cross_lo
    ret
cross_end:
.option pop
.section .rodata
branch_ok: .asciz "SV32 EXEC PASS 1024 cross-region loops\n"
pass: .asciz "SV32 ALIAS PASS loops=4096 cycles=0x"
fail: .asciz "SV32 ALIAS FAIL\n"
newline: .asciz "\n"
