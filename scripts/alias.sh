#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
 -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,sw/bare.ld sw/alias.S -o "$B/alias.elf"
# The test copies these instructions to two adjacent virtual pages.
# A change in link layout must not move the second branch across the edge.
${CROSS_COMPILE}nm -n "$B/alias.elf" | python3 -c '
import sys
addr={x[2]:int(x[0],16) for x in map(str.split,sys.stdin) if len(x)==3}
if addr["cross_hi"]-addr["cross_lo"]!=16 or addr["cross_end"]-addr["cross_hi"]!=16:
    raise SystemExit("Unexpected cross-page code layout")'
${CROSS_COMPILE}objcopy -O binary "$B/alias.elf" images/alias.bin
for n in "$@"; do
    echo "Testing simulator for $n harts"
    CYCLES=10000000 "$B/bin/sim$n" 0x80000000:images/alias.bin
done
