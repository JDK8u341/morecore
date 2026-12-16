#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
iverilog -g2012 -s div_tb -o "$B/div_tb" rtl/alu.sv rtl/div.sv rtl/cluster_div.sv sim/div_tb.sv
vvp "$B/div_tb"
out="$B/div-ref"
verilator --cc --exe --top-module mc_div --Mdir "$out" -O3 rtl/alu.sv rtl/div.sv "$MC/sim/div_reference.cpp"
make -s -C "$out" -f Vmc_div.mk -j"$J" OPT_FAST=-O3
"$out/Vmc_div"
