#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
F="$S/berkeley-softfloat-3-master"
lib="$F/build/Linux-x86_64-GCC/softfloat.a"
make -s -C "$(dirname "$lib")" -j"$J" SPECIALIZE_TYPE=RISCV
cd "$MC"
out="$B/fptest"
verilator --cc --exe --top-module mc_fpu -O3 --Mdir "$out" -CFLAGS "-O3 -I$F/source/include" \
    -LDFLAGS "$lib" rtl/fpu.sv "$MC/sim/fp_reference.cpp"
if [ -f "$out/Vmc_fpu__ALL.a" ]; then unlink "$out/Vmc_fpu__ALL.a"; fi
make -s -C "$out" -f Vmc_fpu.mk -j"$J" OPT_FAST=-O3
"$out/Vmc_fpu" "${1:-2000}"
