#!/bin/bash
# Emit seeded SoftFloat input/output vectors, then execute actual F/D
# instructions with the randomly selected rounding mode on every hart.
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
N=${N:-28}
rounds=${FP_BOARD_ROUNDS:-200}
[[ $N =~ ^[0-9]+$ && $N -ge 1 && $N -le 32 ]]
[[ $rounds =~ ^[0-9]+$ && $rounds -ge 1 && $rounds -le 20000 ]]
JOBS="$J" bash scripts/fptest.sh 1
out="$B/fpboard-$N-$rounds"
mkdir -p "$out"
cd "$out"
"$B/fptest/Vmc_fpu" "$rounds" fpops.dat fpvec.dat
[[ $(stat -c%s fpops.dat) -eq $((rounds*33*8)) ]]
[[ $(stat -c%s fpvec.dat) -eq $((rounds*33*40)) ]]
echo "SoftFloat hardware vectors: $N harts x $((rounds*33)) operations, result bits, rounding mode and all five flags"
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 -DFP_ORACLE \
  -march=rv32imafd_zicsr_zifencei -Wl,--build-id=none,-T,"$MC/sw/bare.ld" -DHARTS="$N" \
  "$MC/sw/mcheck.S" -o fpboard.elf
img="$MC/images/fpboard-$N-$rounds.bin"
${CROSS_COMPILE}objcopy -O binary fpboard.elf "$img"
if [ "${SIM:-0}" = 1 ]; then
    CYCLES=$((2000000+N*rounds*40000)) "$B/bin/sim$N" "0x80000000:$img"
fi
