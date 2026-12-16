#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
N=${N:-2}
L=${L2_BITS:-17}
out="$B/sim-$N-$L"
mkdir -p "$out"
cd "$MC"
files=(rtl/*.sv)
if [ ! -e rtl/fpu.sv ]; then files+=(sim/nofp.sv); fi
verilator --cc --exe --top-module mc_soc -Irtl -GN="$N" -GL="$L" \
   -O3 -CFLAGS "-O3" --Mdir "$out" "${files[@]}" "$MC/sim/main.cpp"
# Verilator 4 may switch between a single and multiple compilation units
# as the model grows. ar -cr keeps obsolete members unless rebuilt.
if [ -f "$out/Vmc_soc__ALL.a" ]; then unlink "$out/Vmc_soc__ALL.a"; fi
make -C "$out" -f Vmc_soc.mk -j"$J" OPT_FAST=-O3
cp "$out/Vmc_soc" "$B/bin/.sim$N.$$"
mv "$B/bin/.sim$N.$$" "$B/bin/sim$N"
