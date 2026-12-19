#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
    -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,sw/bare.ld sw/hp0.S -o "$B/hp0.elf"
${CROSS_COMPILE}objcopy -O binary "$B/hp0.elf" "$B/hp0.bin"
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
    -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,sw/bare.ld sim/console.S -o "$B/console.elf"
${CROSS_COMPILE}objcopy -O binary "$B/console.elf" "$B/console.bin"
iverilog -g2012 -s gp0_tb -Pgp0_tb.BASE=$((0x48002000)) -o "$B/gp0_alt" board/gp0.sv sim/gp0_tb.sv
vvp "$B/gp0_alt"
iverilog -g2012 -Irtl -DMC_HP0 -s priv_tb -o "$B/priv_hp0_tb" rtl/priv.sv sim/priv_tb.sv
vvp "$B/priv_hp0_tb"
iverilog -g2012 -Irtl -DMC_HP0 -DMC_STANDARD -DMC_PL_I2C -s priv_tb \
    -o "$B/priv_i2c_tb" rtl/priv.sv board/i2c.sv sim/priv_tb.sv
vvp "$B/priv_i2c_tb"
iverilog -g2012 -Irtl -s tlb_tb -Ptlb_tb.PA=29 -o "$B/tlb_hp0_tb" \
    rtl/walker.sv rtl/tlb.sv sim/tlb_tb.sv
vvp "$B/tlb_hp0_tb"
iverilog -g2012 -Irtl -s tlb_tb -Ptlb_tb.PA=30 -o "$B/tlb_wide_tb" \
    rtl/walker.sv rtl/tlb.sv sim/tlb_tb.sv
vvp "$B/tlb_wide_tb"
iverilog -g2012 -Irtl -Isim -DMC_HP0 -s hp0_guard_tb -o "$B/hp0_guard_tb" sim/xpm_model.sv \
    rtl/*.sv board/{line_ui,hp0,bridge}.sv sim/hp0_guard_tb.sv
vvp "$B/hp0_guard_tb"
iverilog -g2012 -Irtl -Isim -DMC_HP0 -DMC_FABRIC_IRQ -s bridge_tb -o "$B/hp0_tb" sim/xpm_model.sv \
    rtl/*.sv board/{line_ui,hp0,bridge}.sv sim/bridge_tb.sv
cd "$B"
vvp ./hp0_tb +console
vvp ./hp0_tb
