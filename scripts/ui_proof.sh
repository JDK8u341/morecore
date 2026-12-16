#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
cd "$(dirname "$0")/.."
y=${YOSYS:-yosys}
prepare='read_verilog -formal -sv -D SYNTHESIS -D MC_UI_FORMAL board/line_ui.sv sim/ui_formal.sv; prep -top ui_formal -flatten'
"$y" -Q -T -p "$prepare; sat -seq 2 -tempinduct -maxsteps 8 -prove-asserts -verify -timeout 60"
# A counterexample to "exercised is always zero" at the final
# time step is the desired witness, so use -falsify for the cover.
"$y" -q -p "$prepare; sat -seq 18 -prove-skip 17 -prove exercised 0 -falsify -timeout 60"
echo "MIG native port PASS with completed reads, writes and independent stalls"
