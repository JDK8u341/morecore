#ifndef HARTS
#define HARTS 2
#endif
.section .text.boot,"ax"
.globl _start
_start:
    la t0, fail
    csrw stvec,t0
    mv tp,a0
    li a0,'M'
    li a7,1
    ecall
    la s0,shared
    sw zero,0(s0)
    sw zero,64(s0)
    li t0,0x76543210
    sw t0,128(s0)
    li t1,0xaa
    sb t1,129(s0)
    lh t2,128(s0)
    li t3,-22000
    bne t2,t3,fail
    li t0,-31
    li t1,7
    div t2,t0,t1
    li t3,-4
    bne t2,t3,fail
    mul t2,t2,t1
    li t3,-28
    bne t2,t3,fail
#ifdef L2_WRITEBACK
    /* Exercise all four DDR transfers of each dirty victim. 128 KiB stride
       forces the same L1 and L2 sets, outside the upload page. */
    li s2,0x80004000
    li s3,0x20000
    li s4,0x80144000
    li t3,0x76e91bc5
    mv t0,s2
6:  li t1,16
    mv t2,t0
7:  xor t4,t2,t3
    sw t4,0(t2)
    addi t2,t2,4
    addi t1,t1,-1
    bnez t1,7b
    add t0,t0,s3
    bltu t0,s4,6b
    fence rw,rw
    mv t0,s2
8:  li t1,16
    mv t2,t0
9:  xor t4,t2,t3
    lw t5,0(t2)
    bne t4,t5,fail
    addi t2,t2,4
    addi t1,t1,-1
    bnez t1,9b
    add t0,t0,s3
    bltu t0,s4,8b
#endif
    /* Prime both jump opcodes. On the predicted path, the instruction
       at the destination consumes the link in rs1 or rs2 immediately. */
    la s2,jal_ret
    la s3,indirect_ret
    la s4,indirect
    li s5,1024
link_loop:
    addi s5,s5,-1
    jal t5,direct
jal_ret:
    addi t0,zero,0
    jalr t6,0(s4)
indirect_ret:
    bnez s5,link_loop
    j after_link
direct:
    addi t4,t5,0
    bne t4,s2,fail
    jalr zero,0(t5)
indirect:
    add t4,zero,t6
    bne t4,s3,fail
    jalr zero,0(t6)
after_link:
    li s1,1
1:  li t0,HARTS
    bge s1,t0,worker
    mv a0,s1
    la a1,secondary
    li a2,0x1234
    li a6,0
    li a7,0x48534d
    ecall
    bnez a0,fail
    addi s1,s1,1
    j 1b
secondary:
    mv tp,a0
    la t0,fail
    csrw stvec,t0
    li t0,0x1234
    bne a1,t0,fail
    la s0,shared
    lw t0,128(s0)
    li t1,0x7654aa10
    bne t0,t1,fail
worker:
    li t0,32
    li t1,1
2:  amoadd.w.aqrl t2,t1,(s0)
    addi t0,t0,-1
    bnez t0,2b
    addi s1,s0,64
3:  lr.w.aq t2,(s1)
    addi t2,t2,1
    sc.w.rl t3,t2,(s1)
    bnez t3,3b
    bnez tp,park
    li t1,HARTS
4:  lw t0,64(s0)
    blt t0,t1,4b
    bne t0,t1,fail
    lw t0,0(s0)
    li t1,HARTS*32
    bne t0,t1,fail
    la s0,pass_msg
    j puts
fail:
    la s0,fail_msg
puts:
    li a7,1
5:  lbu a0,0(s0)
    beqz a0,shutdown
    ecall
    addi s0,s0,1
    j 5b
shutdown:
    li a7,8
    ecall
park:
    wfi
    j park
.section .rodata
pass_msg: .asciz " SMP PASS\n"
fail_msg: .asciz " SMP FAIL\n"
.section .data
.balign 64
shared: .space 192
