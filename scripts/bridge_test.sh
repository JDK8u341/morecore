#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
if [[ -e board/gp0.sv ]]; then
    iverilog -g2012 -s gp0_tb -o "$B/gp0_tb" board/gp0.sv sim/gp0_tb.sv
    vvp "$B/gp0_tb"
fi
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
    -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,sw/bare.ld -DHARTS=2 \
    -DL2_WRITEBACK sw/smoke.S -o "$B/bridge.elf"
${CROSS_COMPILE}objcopy -O binary "$B/bridge.elf" images/bridge.bin
iverilog -g2012 -Irtl -s bridge_tb -o "$B/bridge_tb" sim/xpm_model.sv \
    rtl/*.sv board/line_axi.sv board/bridge.sv sim/bridge_tb.sv
vvp "$B/bridge_tb"
