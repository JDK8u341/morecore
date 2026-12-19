/* SPDX-License-Identifier: Apache-2.0 */
/* Use the real SBI and two harts with no host consuming the TX FIFO.
 * The second hart starts only after 512 overflowing puts have returned.
 * Its first character must also be dropped. Then echo one byte to prove
 * RX and TX work again after the host has drained the backlog. */
.section .text.boot,"ax"
.globl _start
_start:
    li s0,0
    li s1,4608
    li a7,1
1:  mv a0,s0
    ecall
    addi s0,s0,1
    bne s0,s1,1b
    li a7,0x48534d
    li a6,0
    li a0,1
    la a1,second
    li a2,0
    ecall
2:  wfi
    j 2b
second:
    li a0,'!'
    li a7,1
    ecall
    li a7,2
3:  ecall
    bltz a0,3b
    li a7,1
    ecall
    li a0,10
    ecall
    li a7,8
    ecall
    j 2b
