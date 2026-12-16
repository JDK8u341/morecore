#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
    -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,sw/bare.ld -DHARTS=2 \
    -DL2_WRITEBACK sw/smoke.S -o "$B/bridge.elf"
${CROSS_COMPILE}objcopy -O binary "$B/bridge.elf" images/bridge.bin
iverilog -g2012 -Irtl -s bridge_tb -o "$B/bridge_tb" sim/xpm_model.sv \
    rtl/*.sv board/line_axi.sv board/bridge.sv sim/bridge_tb.sv
vvp "$B/bridge_tb"
