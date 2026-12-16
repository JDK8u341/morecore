.section .text.boot,"ax"
.globl _start
_start:
    la sp,_stack
    la t0,_bss_start
    la t1,_bss_end
1:  sw zero,0(t0)
    addi t0,t0,4
    bltu t0,t1,1b
    la t0,trap
    csrw stvec,t0
    call worker
2:  wfi
    j 2b
trap:
    li a0,'!'
    li a7,1
    ecall
    li a7,8
    ecall
    j 2b
