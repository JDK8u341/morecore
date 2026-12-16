.section .text.boot,"ax"
.globl _start
_start:
    j init
    j returned
trap:
    csrr a1,sepc
    li a0,2
returned:
    la s0,job
    lw s1,0(s0)
    beqz a0,pass
    sw a0,4(s0)
    mv s3,a1
    li t0,2
    beq a0,t0,1f
    la a0,failed
    j 2f
1:  la a0,trapped
2:  call print
    li s4,8
3:  srli a0,s3,28
    slli s3,s3,4
    addi a0,a0,48
    li t0,58
    bltu a0,t0,4f
    addi a0,a0,39
4:  li a7,1
    ecall
    addi s4,s4,-1
    bnez s4,3b
    la a0,newline
    j next
pass:
    la a0,ok
next:
    call print
    addi s1,s1,12
    j loop
init:
    la t0,trap
    csrw stvec,t0
    la s0,job
    sw zero,4(s0)
    la s1,jobs
loop:
    sw s1,0(s0)
    lw a0,0(s1)
    beqz a0,done
    call print
    lw t0,4(s1)
    lw t1,8(s1)
    li t2,0x80200000
1:  lw t3,0(t0)
    sw t3,0(t2)
    addi t0,t0,4
    addi t2,t2,4
    bltu t0,t1,1b
    fence.i
    li t0,0x80200000
    jr t0
done:
    lw t0,4(s0)
    la a0,suitepass
    beqz t0,1f
    la a0,suitefail
1:  call print
    li a7,8
    ecall
    j .
print:
    mv a2,a0
    li a7,1
1:  lbu a0,0(a2)
    beqz a0,2f
    ecall
    addi a2,a2,1
    j 1b
2:  ret
.section .rodata
failed: .asciz " FAIL case 0x"
trapped: .asciz " FAIL exception at 0x"
ok: .asciz " ok\n"
newline: .asciz "\n"
suitefail: .asciz "ISA FAIL\n"
suitepass: .asciz "ISA PASS\n"
.section .data
.balign 64
job: .space 8
.include "cases.inc"
