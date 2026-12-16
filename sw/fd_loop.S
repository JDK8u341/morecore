/* SPDX-License-Identifier: Apache-2.0
 * Eight independent chains per hart. Each loop has 64 single and
 * 64 double precision fused multiply-adds. Choose integers for exact
 * final results and check every chain and all five exception flags.
 */
.text
.globl fd_loop
.type fd_loop,@function
fd_loop:
    li t0,3
    li t1,5
    fcvt.s.w f28,t0
    fcvt.s.w f29,t1
    li t0,7
    li t1,11
    fcvt.d.w f30,t0
    fcvt.d.w f31,t1
    slli a0,a0,3
    mv t0,a0
    .irp reg,0,1,2,3
    fcvt.s.w f\reg,t0
    addi t0,t0,1
    .endr
    .irp reg,4,5,6,7
    fcvt.d.w f\reg,t0
    addi t0,t0,1
    .endr
    mv t0,a1
1:
    .rept 16
    fmadd.s f0,f28,f29,f0
    fmadd.d f4,f30,f31,f4
    fmadd.s f1,f28,f29,f1
    fmadd.d f5,f30,f31,f5
    fmadd.s f2,f28,f29,f2
    fmadd.d f6,f30,f31,f6
    fmadd.s f3,f28,f29,f3
    fmadd.d f7,f30,f31,f7
    .endr
    addi t0,t0,-1
    bnez t0,1b
    li t1,16*15
    mul t1,t1,a1
    add t1,t1,a0
    .irp reg,0,1,2,3
    fcvt.w.s t0,f\reg,rtz
    bne t0,t1,2f
    addi t1,t1,1
    .endr
    li t1,16*77
    mul t1,t1,a1
    add t1,t1,a0
    addi t1,t1,4
    .irp reg,4,5,6,7
    fcvt.w.d t0,f\reg,rtz
    bne t0,t1,2f
    addi t1,t1,1
    .endr
    frflags a0
    ret
2:
    li a0,1
    ret
.size fd_loop,.-fd_loop
