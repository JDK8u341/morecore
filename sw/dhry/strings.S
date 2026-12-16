/* SPDX-License-Identifier: Apache-2.0
 * RV32 little-endian string comparison. The word path only inspects
 * aligned words and checks for termination before the next load.
 * This keeps each access inside the input's mapped page. */
.text
.p2align 2
.globl strcmp
.type strcmp,@function
strcmp:
    or t0,a0,a1
    andi t0,t0,3
    bnez t0,.Lbyte
.Laligned:
    li t3,0x01010101
    li t4,0x80808080
.Lword:
    .set .Lo,0
    .rept 8
    lw t0,0(a0)
    lw t1,.Lo(a1)
    addi a0,a0,4
    sub t2,t0,t3
    not t5,t0
    and t2,t2,t5
    and t2,t2,t4
    bne t0,t1,.Llast
    bnez t2,.Lequal
    .set .Lo,.Lo+4
    .endr
    addi a1,a1,(8*4)
    j .Lword
.Llast:
    /* t2 has at least one bit set at the first different byte
     * or zero byte. A borrow can mark later bytes as well. */
    xor t5,t0,t1
    or t2,t2,t5
    slli t6,t2,16
    andi t4,t2,255
    li t3,0xff0000
    bnez t4,.Llow
    bnez t6,.Lsecond
    and t3,t2,t3
    beqz t3,.Lhigh
    srli t0,t0,16
    srli t1,t1,16
    j .Llow
.Lsecond:
    srli t0,t0,8
    srli t1,t1,8
    j .Llow
.Lhigh:
    srli t0,t0,24
    srli t1,t1,24
.Llow:
    andi t0,t0,255
    andi t1,t1,255
.Lresult:
    sub a0,t0,t1
    ret
.Lequal:
    li a0,0
    ret
.Lbyte:
    xor t2,a0,a1
    andi t2,t2,3
    bnez t2,.Lunaligned
.Lpeel:
    lbu t0,0(a0)
    lbu t1,0(a1)
    addi a0,a0,1
    addi a1,a1,1
    bne t0,t1,.Lresult
    beqz t0,.Lequal
    andi t2,a0,3
    bnez t2,.Lpeel
    j .Laligned
.Lunaligned:
    lbu t0,0(a0)
    lbu t1,0(a1)
    addi a0,a0,1
    addi a1,a1,1
    bne t0,t1,.Lresult
    bnez t0,.Lunaligned
    j .Lequal
.size strcmp,.-strcmp
.globl strcpy
.type strcpy,@function
strcpy:
    mv a2,a0
    or t0,a0,a1
    andi t0,t0,3
    bnez t0,2f
    li t3,0x01010101
    li t4,0x80808080
1:  lw t0,0(a1)
    addi a1,a1,4
    sub t2,t0,t3
    not t1,t0
    and t2,t2,t1
    and t2,t2,t4
    bnez t2,4f
    sw t0,0(a2)
    addi a2,a2,4
    j 1b
4:  addi a1,a1,-4
2:  lbu t0,0(a1)
    addi a1,a1,1
    sb t0,0(a2)
    addi a2,a2,1
    bnez t0,2b
    ret
.size strcpy,.-strcpy
.globl memcpy
.type memcpy,@function
memcpy:
    mv a3,a0
    or t0,a0,a1
    andi t0,t0,3
    bnez t0,3f
    li a4,16
    bltu a2,a4,2f
1:  lw t0,0(a1)
    lw t1,4(a1)
    lw t2,8(a1)
    lw t3,12(a1)
    sw t0,0(a3)
    sw t1,4(a3)
    sw t2,8(a3)
    sw t3,12(a3)
    addi a1,a1,16
    addi a3,a3,16
    addi a2,a2,-16
    bgeu a2,a4,1b
2:  li a4,4
    bltu a2,a4,3f
4:  lw t0,0(a1)
    addi a1,a1,4
    addi a2,a2,-4
    sw t0,0(a3)
    addi a3,a3,4
    bgeu a2,a4,4b
3:  beqz a2,6f
5:  lbu t0,0(a1)
    addi a1,a1,1
    addi a2,a2,-1
    sb t0,0(a3)
    addi a3,a3,1
    bnez a2,5b
6:  ret
.size memcpy,.-memcpy
