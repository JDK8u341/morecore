#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
N=${N:-26}
[[ $N =~ ^[0-9]+$ && $N -ge 1 && $N -le 32 ]]
for layout in same spread; do
    options=()
    if [[ $layout == spread ]]; then options+=(-DSPREAD); fi
    f=probes-$N-$layout
    ${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
      -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,sw/bare.ld \
      -DHARTS="$N" -DREPS="${REPS:-2048}" "${options[@]}" sw/probes.S -o "$B/$f.elf"
    ${CROSS_COMPILE}objcopy -O binary "$B/$f.elf" "images/$f.bin"
    if [[ ${SIM:-1} == 1 ]]; then
        CYCLES=100000000 "$B/bin/sim$N" "0x80000000:images/$f.bin"
    fi
done
