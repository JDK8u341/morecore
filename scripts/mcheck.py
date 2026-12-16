#!/usr/bin/env python3
"""Generate directed and seeded random RV32M reference data."""
import random,struct,sys

def signed(x):
    return x-2**32 if x >= 2**31 else x

def check(a,b):
    x,y=signed(a),signed(b)
    sgn=-1 if (x<0)!=(y<0) else 1
    q=sgn*(abs(x)//abs(y)) if y else -1
    means=(a,b,a*b,(x*y)>>32,(x*b)>>32,(a*b)>>32,
           q,a//b if b else -1,x-q*y,a%b if b else a)
    return struct.pack("<10I",*(v&0xffffffff for v in means))

special=sorted({(n+d)&0xffffffff for i in (0,1,7,8,15,16,17,23,24,30,31,32)
                 for n in (1<<i,-(1<<i)) for d in (-1,0,1)})
randoms=random.Random(0x4D430200)
with open(sys.argv[1],"wb") as out:
    for a in special:
        for b in special:
            out.write(check(a,b))
    for i in range(8192):
        a=randoms.getrandbits(32)
        b=randoms.getrandbits(32 if i%2 else randoms.randrange(33))
        out.write(check(a,b))
    print(f"RV32M {out.tell()//40} vectors, {out.tell()//5} results")
