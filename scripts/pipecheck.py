#!/usr/bin/env python3
"""Generate position-independent RV32IM sequences for differential testing.

The linked .pipe bytes execute unchanged in qemu-riscv32 and on every
PL hart. Each block leaves its final bytes and GPRs in a 256-byte record.
The dispatch code assigns a private buffer to each hart.
"""
import random
import sys

seed = int(sys.argv[1],0)
blocks = int(sys.argv[2])
r = random.Random(seed)
print(".option norvc\n.option norelax\n.section .pipe,\"ax\"\n.globl test_body\ntest_body:")
regs = [f"x{i}" for i in range(5,28)]
pick = lambda: r.choice(regs)
for reg in regs:
    print(f"li {reg},0x{r.getrandbits(32):08x}")
for i in range(blocks):
    for off in range(0,128,4):
        print(f"sw {pick()},{off}(sp)")
    print("li x28,16\n1:")
    prev = pick()
    for j in range(80):
        # Deliberately create RAW and WAW hazards. Other operands
        # are sampled independently, including x0 and the loop counter.
        a = prev if r.random()<0.68 else pick()
        b = r.choice([prev,pick(),pick(),"x0","x28"])
        d = pick()
        kind = r.randrange(24)
        if kind < 8:
            f = r.choice("add sub xor or and slt sltu sll srl sra".split())
            print(f"{f} {d},{a},{b}")
        elif kind < 12:
            f = r.choice("addi xori ori andi slti sltiu slli srli srai".split())
            imm = r.randrange(32) if f in ("slli","srli","srai") else r.randrange(-2048,2048)
            print(f"{f} {d},{a},{imm}")
        elif kind < 15:
            f = r.choice("mul mulh mulhu mulhsu div divu rem remu".split())
            print(f"{f} {d},{a},{b}")
        elif kind < 19:
            s,l,n = r.choice([("sw","lw",4),("sh","lh",2),("sh","lhu",2),
                               ("sb","lb",1),("sb","lbu",1)])
            off = r.randrange(0,128,n)
            if r.getrandbits(1):
                print(f"{s} {a},{off}(sp)")
            print(f"{l} {d},{off}(sp)")
        elif kind < 22:
            f = r.choice("blt bltu bge bgeu beq bne".split())
            print(f"{f} {a},{b},2f\naddi {d},{a},{r.randrange(-2048,2048)}\n2: xor {d},{d},{b}")
        else:
            # Consume the link immediately at the target. Subtract a
            # PC-relative base so the linked address cancels exactly.
            print("auipc x29,0")
            print("jal x30,2f" if kind==22 else "jalr x30,12(x29)")
            print(f"addi {d},{d},1\n2: sub x31,x30,x29\nadd {d},{a},x31")
        prev = d
    # Access one BRAM row through different registers, with byte,
    # halfword and word writes followed immediately by dependent reads.
    # Mismatched displacements include unaligned bases with aligned EAs.
    for shift,store,load,width in [(0,"sw","lw",4),(1,"sb","lw",1),
                                   (-3,"sh","lhu",2),(7,"sw","lb",4),
                                   (2,"sb","lbu",1),(9,"sh","lw",2)]:
        base=4*r.randrange(32)
        store_offset=base+width*r.randrange(4//width)
        read_offset=base if load=="lw" else store_offset
        print(f"addi x29,sp,{shift}")
        print(f"{store} {pick()},{store_offset}(sp)")
        dest=pick()
        print(f"{load} {dest},{read_offset-shift}(x29)")
        print(f"xor {dest},{dest},{pick()}")
    if i>=16:
        # Same BRAM row on different physical pages. Both records
        # have been initialized and neither access can run out of bounds.
        print("li x29,-4096\nadd x29,x29,sp")
        print(f"sw {pick()},64(sp)\nlw {pick()},64(x29)")
    print("addi x28,x28,-1\nbnez x28,1b")
    for k,reg in enumerate(regs):
        print(f"sw {reg},{128+4*k}(sp)")
    for off in range(220,256,4):
        print(f"sw zero,{off}(sp)")
    print("addi sp,sp,256")
print("ret")
