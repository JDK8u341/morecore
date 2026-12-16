#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
v=${VIVADO_VERILOG:-${XILINX_VIVADO:-/opt/Xilinx/Vivado/2026.1}/data/verilog/src}
for unit in logic mul product; do
    args=()
    case $unit in
        logic)   rtl=(rtl/alu.sv) ;;
        mul)     rtl=(rtl/mul.sv)
                 args=("+count=${MUL_VECTORS:-30000}") ;;
        product) rtl=(rtl/mul.sv rtl/fpu.sv)
                 args=("+count=${FP_PRODUCT_VECTORS:-30000}") ;;
    esac
    tb=${unit}_tb
    iverilog -g2012 -s "$tb" -o "$B/${unit}_sim" "${rtl[@]}" "sim/$tb.sv"
    vvp "$B/${unit}_sim" "${args[@]}"
    if [[ -r "$v/unisims/DSP48E1.v" ]]; then
        iverilog -g2012 -DSYNTHESIS -s "$tb" -s glbl -o "$B/${unit}_dsp" \
            "${rtl[@]}" "sim/$tb.sv" "$v"/{glbl,unisims/DSP48E1}.v
        vvp "$B/${unit}_dsp" "${args[@]}"
    fi
done
