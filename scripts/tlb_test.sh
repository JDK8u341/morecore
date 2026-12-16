#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
iverilog -g2012 -Irtl -s tlb_tb -o "$B/tlb_tb" rtl/walker.sv rtl/tlb.sv sim/tlb_tb.sv
vvp "$B/tlb_tb"
