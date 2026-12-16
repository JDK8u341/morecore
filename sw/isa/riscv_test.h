#ifndef MORECORE_RISCV_TEST_H
#define MORECORE_RISCV_TEST_H
/* RISC-V scalar test port. No user-mode ambiguity: the bare verifier
 * runs the unprivileged instruction tests from supervisor mode. */
#define RVTEST_RV32U
#define RVTEST_RV32UF
#define TESTNUM gp
#define RVTEST_CODE_BEGIN \
    .section .text.boot,"ax"; .globl _start; _start:; \
    li gp,0; li t0,0x6000; csrs sstatus,t0; fscsr zero;
#define RVTEST_CODE_END j .
#define RVTEST_FAIL mv a1,gp; li a0,1; li t0,0x80000004; jr t0
#define RVTEST_PASS li a0,0; li t0,0x80000004; jr t0
#define RVTEST_DATA_BEGIN .balign 16; begin_signature:
#define RVTEST_DATA_END end_signature:
#endif
