// Test vectors reside in PL DDR. Every M-extension result is compared
// with a Python arbitrary-precision oracle. a1 and t1/t2 remain available
// for a debugger if the test stops on a mismatching vector.
.section .text.boot,"ax"
.globl _start
_start:
    la t0,failed
    csrw stvec,t0
#ifdef HARTS
    // Start a real copy of the checker on every physical pipeline. Publish
    // both ready and completion with separate, cache-line-aligned atomic masks.
    la s6,masks
    sw zero,0(s6)
    sw zero,64(s6)
    fence rw,rw
    li s3,1
    li tp,0
launch:
    li t0,HARTS
    bgeu s3,t0,worker
    mv a0,s3
    la a1,secondary
    li a2,0
    li a6,0
    li a7,0x48534d
    ecall
    bnez a0,failed
    addi s3,s3,1
    j launch
secondary:
    mv tp,a0
    la t0,failed
    csrw stvec,t0
    la s6,masks
worker:
    li s4,1
    sll s4,s4,tp
    li s5,-1
    srli s5,s5,(32-HARTS)
    amoor.w.aqrl zero,s4,(s6)
wait_start:
    lw t0,0(s6)
    bne t0,s5,wait_start
    fence rw,rw
#endif
    la a1,vectors
    la a2,vectors_end
.macro check op,ofs
    \op t1,s0,s1
    lw t2,\ofs(a1)
    bne t1,t2,failed
.endm
#ifdef PIPE_ORACLE
    li sp,0x88000000
    slli t0,tp,16
    add sp,sp,t0
    call pipe_body
    li s4,1
    sll s4,s4,tp
    li s5,-1
    srli s5,s5,(32-HARTS)
    la s6,masks
    la a1,vectors
    la a2,vectors_end
    li t0,RECORD_BYTES
    sub t3,sp,t0
1:  lw t1,0(t3)
    lw t2,0(a1)
    bne t1,t2,failed
    addi t3,t3,4
    addi a1,a1,4
#elif defined FP_ORACLE
    li t0,0x6000
    csrs sstatus,t0
    la s7,ops
    // Rotate the starting record by hart. Simultaneous requests can
    // now differ in opcode, precision, rounding mode and operands.
    // Each hart still executes the entire table exactly once.
    mv s9,a1
    sub t0,a2,a1
    li t1,40*HARTS
    divu t0,t0,t1
    mul t0,t0,tp
    slli t1,t0,3
    add s7,s7,t1
    slli t0,t0,5
    add t1,t1,t0
    add a1,a1,t1
    mv s10,a1
    li s8,0x8a100000
    slli t1,tp,6
    add s8,s8,t1
1:  fld f0,0(a1)
    fld f1,8(a1)
    fld f2,16(a1)
    lw t0,32(a1)
    lw t5,36(a1)
    andi t6,t5,224
    fscsr t6
    jalr ra,0(s7)
    frcsr t4
    andi t2,t5,255
    bne t4,t2,failed
    andi t5,t5,256
    bnez t5,4f
    fsd f3,0(s8)
    lw t1,4(s8)
    lw t2,28(a1)
    bne t1,t2,failed
    lw t1,0(s8)
4:  lw t2,24(a1)
    bne t1,t2,failed
    addi a1,a1,40
    addi s7,s7,8
#elif defined SHIFT_ORACLE
1:
.irp bits,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    lw s0,0(a1)
    lw s1,4(a1)
    check sll,8
    slli t1,s0,\bits
    bne t1,t2,failed
    check srl,12
    srli t1,s0,\bits
    bne t1,t2,failed
    check sra,16
    srai t1,s0,\bits
    bne t1,t2,failed
    addi a1,a1,20
.endr
#else
1:  lw s0,0(a1)
    lw s1,4(a1)
    check mul,8
    check mulh,12
    check mulhsu,16
    check mulhu,20
    check div,24
    check divu,28
    check rem,32
    check remu,36
    addi a1,a1,40
#endif
    bltu a1,a2,1b
#ifdef FP_ORACLE
    // Wrap once to visit the prefix skipped above. After the second
    // range the endpoints are identical and execution falls through.
    mv a1,s9
    mv a2,s10
    mv s10,s9
    la s7,ops
    bltu a1,a2,1b
#endif
#ifdef HARTS
    addi s6,s6,64
    amoor.w.aqrl zero,s4,(s6)
    bnez tp,park
wait_done:
    lw t0,0(s6)
    bne t0,s5,wait_done
    j success
park:
    wfi
    j park
success:
#endif
    la s0,good
    j puts
failed:
    la s0,bad
puts:
    li a7,1
2:  lbu a0,0(s0)
    beqz a0,3f
    ecall
    addi s0,s0,1
    j 2b
3:  li a7,8
    ecall
    j 3b
#ifdef PIPE_ORACLE
.balign 64
pipe_body:
.incbin "pipe.code"
#endif
.section .rodata
#ifdef PIPE_ORACLE
good: .asciz "PIPE QEMU ALL PASS\n"
bad: .asciz "PIPE QEMU FAIL\n"
.balign 64
vectors:
.incbin "pipe.dat"
#elif defined FP_ORACLE
good: .asciz "FP ORACLE ALL PASS\n"
bad: .asciz "FP ORACLE FAIL\n"
.balign 64
ops:
.incbin "fpops.dat"
.balign 64
vectors:
.incbin "fpvec.dat"
#elif defined SHIFT_ORACLE
good: .asciz "SHIFTS ALL PASS\n"
bad: .asciz "SHIFTS FAIL\n"
.balign 64
vectors:
.incbin "shifts.dat"
#else
#ifdef HARTS
good: .asciz "RV32M ALL PASS\n"
#else
good: .asciz "RV32M PASS\n"
#endif
bad: .asciz "RV32M FAIL\n"
.balign 64
vectors:
.incbin "mcheck.dat"
#endif
vectors_end:
#ifdef HARTS
.section .data
.balign 64
masks: .space 128
#endif
