/* General-purpose RV32 string primitives, no assumptions about operands.
 * The aligned fast path never crosses a page with a single load. */
.text
.p2align 2
.globl strcmp
.type strcmp,@function
strcmp:
    or t0,a0,a1
    andi t0,t0,3
    bnez t0,2f
    li t3,0x01010101
    li t4,0x80808080
1:  lw t0,0(a0)
    lw t1,0(a1)
    sub t2,t0,t3
    bne t0,t1,2f
    not t0,t0
    and t2,t2,t0
    and t2,t2,t4
    addi a0,a0,4
    addi a1,a1,4
    beqz t2,1b
    li a0,0
    ret
2:  lbu t0,0(a0)
    lbu t1,0(a1)
    addi a0,a0,1
    addi a1,a1,1
    bne t0,t1,3f
    bnez t0,2b
3:  sub a0,t0,t1
    ret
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
