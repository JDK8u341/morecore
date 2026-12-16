#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
 -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,sw/bare.ld sw/alias.S -o "$B/alias.elf"
${CROSS_COMPILE}objcopy -O binary "$B/alias.elf" images/alias.bin
for n in "$@"; do
    echo "Testing simulator for $n harts"
    CYCLES=10000000 "$B/bin/sim$n" 0x80000000:images/alias.bin
done
