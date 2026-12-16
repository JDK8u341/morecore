// Linux syscall wrapper for the reference, outside the replayed section.
.option norelax
.section .text
.globl _start
_start:
    la sp,records
    call test_body
    li a0,1
    la a1,records
    li a2,RECORD_BYTES
    li a7,64
    ecall
    li t0,RECORD_BYTES
    sub a0,a0,t0
    snez a0,a0
    li a7,93
    ecall
    .section .bss
    .balign 64
records:
    .space RECORD_BYTES
