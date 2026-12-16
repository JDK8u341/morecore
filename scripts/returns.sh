#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
N=${N:-2}
[[ $N =~ ^[0-9]+$ && $N -ge 1 && $N -le 32 ]]
elf="$B/returns-$N.elf"
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
    -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,sw/bare.ld \
    -DHARTS="$N" sw/returns.S -o "$elf"
${CROSS_COMPILE}objcopy -O binary "$elf" "images/returns-$N.bin"
if [ "${SIM:-1}" = 1 ]; then
    CYCLES=160000000 "$B/bin/sim$N" "0x80000000:images/returns-$N.bin"
fi
