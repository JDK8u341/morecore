#!/bin/bash
# Alternate ownership of congruent cache lines on all harts.
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
N=${N:-2}
[[ $N =~ ^[0-9]+$ && $N -ge 1 && $N -le 32 ]]
elf="$B/recall-$N.elf"
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
    -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,sw/bare.ld \
    -DHARTS="$N" -DROUNDS="${RECALL_ROUNDS:-64}" sw/recall.S -o "$elf"
${CROSS_COMPILE}objcopy -O binary "$elf" "images/recall-$N.bin"
if [ "${SIM:-1}" = 1 ]; then
    CYCLES=160000000 "$B/bin/sim$N" "0x80000000:images/recall-$N.bin"
fi
