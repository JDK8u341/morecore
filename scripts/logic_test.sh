#!/bin/bash
set -eo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
v=${VIVADO_VERILOG:-${XILINX_VIVADO:-/opt/Xilinx/Vivado/2026.1}/data/verilog/src}
iverilog -g2012 -s logic_tb -o "$B/logic_sim" rtl/alu.sv sim/logic_tb.sv
vvp "$B/logic_sim"
if [[ -r "$v/unisims/DSP48E1.v" ]]; then
    iverilog -g2012 -DSYNTHESIS -s logic_tb -s glbl -o "$B/logic_dsp" \
        rtl/alu.sv sim/logic_tb.sv "$v"/{glbl,unisims/DSP48E1}.v
    vvp "$B/logic_dsp"
fi
