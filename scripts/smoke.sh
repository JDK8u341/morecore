#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
N=${N:-2}
elf="$B/smoke$N.elf"
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
 -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,sw/bare.ld -DHARTS="$N" sw/smoke.S -o "$elf"
${CROSS_COMPILE}objcopy -O binary "$elf" "images/smoke$N.bin"
${CROSS_COMPILE}objdump -d "$elf" >"$B/smoke$N.dis"
if [ "${SIM:-1}" = 1 ] && [ -x "$B/bin/sim$N" ]; then "$B/bin/sim$N" "0x80000000:images/smoke$N.bin"; fi
