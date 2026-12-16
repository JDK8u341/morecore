#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
cd "$(dirname "$0")/.."
y=${YOSYS:-yosys}
for dual in 0 1; do
    "$y" -Q -T -p "read_verilog -formal -sv -D SYNTHESIS -D MC_VALID_FORMAL rtl/valid.sv;
        chparam -set DUAL $dual mc_valid64; prep -top mc_valid64; memory_map; opt;
        sat -seq 2 -tempinduct -maxsteps 6 -set-assumes -prove-asserts -verify -timeout 60"
    echo "VALID MAP PROOF DUAL=$dual PASS"
done
