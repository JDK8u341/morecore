#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
source "$(dirname "$0")/env.sh"
N=${N:-28}
loops=${FD_LOOPS:-4096}
[[ $N =~ ^[0-9]+$ && $N -ge 1 && $N -le 32 ]]
[[ $loops =~ ^[0-9]+$ && $loops -ge 1 && $loops -le 65536 ]]
out="$B/fdrate-$N-$loops"
mkdir -p "$out"
cd "$out"
sw="$MC/sw"
cc=(${CROSS_COMPILE}gcc -O2 -ffreestanding -fno-pic -mcmodel=medany -msmall-data-limit=0
    -march=rv32imafd_zicsr_zifencei -mabi=ilp32 -mstrict-align -mno-relax -nostdlib -static
    -Wl,--build-id=none,-T,"$sw/dhry/bare.ld" -DFDRATE -DHARTS="$N" -DRUNS="$loops")
"${cc[@]}" "$sw/dhry/boot.S" "$sw/dhry/bare.c" "$sw/fdrate.c" "$sw/fd_loop.S" -o fdrate.elf
${CROSS_COMPILE}objdump -d --disassemble=fd_loop fdrate.elf >fd_loop.dis
for suffix in s d;do
    [[ $(grep -c -w "fmadd\.$suffix" fd_loop.dis) -eq 64 ]]
done
img="$MC/images/fdrate-$N-$loops.bin"
${CROSS_COMPILE}objcopy -O binary fdrate.elf "$img"
echo "$N harts x $loops iterations x (64 FMADD.S + 64 FMADD.D)"
if [ "${SIM:-0}" = 1 ]; then
    CYCLES=$((10000000+N*loops*128*150)) "$B/bin/sim$N" "0x80000000:$img"
fi
