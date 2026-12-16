.text
.balign 64
.globl mul_loop
mul_loop:
    lw t0,0(a0)
    lw t1,4(a0)
    lw t2,8(a0)
    lw t3,12(a0)
    lw t4,16(a0)
    lw t5,20(a0)
    lw t6,24(a0)
    lw a2,28(a0)
    li a3,0x9e3779b9
    li a4,0x6ce55687
1:  .rept 32
    mul t0,t0,a3
    mul t1,t1,a4
    mul t2,t2,a3
    mul t3,t3,a4
    mul t4,t4,a3
    mul t5,t5,a4
    mul t6,t6,a3
    mul a2,a2,a4
    .endr
    addi a1,a1,-1
    bnez a1,1b
    sw t0,0(a0)
    sw t1,4(a0)
    sw t2,8(a0)
    sw t3,12(a0)
    sw t4,16(a0)
    sw t5,20(a0)
    sw t6,24(a0)
    sw a2,28(a0)
    ret
