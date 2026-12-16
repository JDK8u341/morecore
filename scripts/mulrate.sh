#!/bin/bash
# Bare-metal multiplication throughput and result validation. Not DMIPS.
set -euo pipefail
source "$(dirname "$0")/env.sh"
N=${N:-14}
loops=${MUL_LOOPS:-2048000}
[[ $N =~ ^[0-9]+$ && $N -ge 1 && $N -le 32 ]]
[[ $loops =~ ^[0-9]+$ && $loops -ge 1 && $loops -le 10000000 ]]
out="$B/mulrate-$N-$loops"
mkdir -p "$out"
cd "$out"
python3 - "$N" "$loops" >mul_expected.h <<'PY'
import sys
n,loops=map(int,sys.argv[1:])
print('static const uint32_t mul_expected[HARTS][8]={')
for h in range(n):
    v=[]
    for i in range(8):
        initial=0x41acbe01+h*16+i*2
        scale=pow([0x9e3779b9,0x6ce55687][i&1], loops*32, 1<<32)
        v.append(hex((initial*scale)&0xffffffff))
    print('{'+','.join(v)+'},')
print('};')
PY
sw="$MC/sw"
cc=(${CROSS_COMPILE}gcc -O2 -I. -ffreestanding -fno-pic -mcmodel=medany -msmall-data-limit=0
    -march=rv32ima_zicsr_zifencei -mabi=ilp32 -mstrict-align -mno-relax -nostdlib -static
    -Wl,--build-id=none,-T,"$sw/dhry/bare.ld" -DMULRATE -DHARTS="$N" -DRUNS="$loops")
"${cc[@]}" "$sw/dhry/boot.S" "$sw/dhry/bare.c" "$sw/mulrate.c" "$sw/mul_loop.S" -o mulrate.elf
${CROSS_COMPILE}objdump -d --disassemble=mul_loop mulrate.elf >mul_loop.dis
[[ $(grep -c -w mul mul_loop.dis) -eq 256 ]]
img="$MC/images/mulrate-$N-$loops.bin"
${CROSS_COMPILE}objcopy -O binary mulrate.elf "$img"
echo "MUL $N harts x $loops iterations x 256 instructions"
if [ "${SIM:-0}" = 1 ]; then
    CYCLES=$((10000000+loops*300)) "$B/bin/sim$N" "0x80000000:$img"
fi
