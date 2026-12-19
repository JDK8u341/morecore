#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Exercise the wide platform's private caches, shared refill and dirty
# recalls in RTL. Only the local DDR model is needed for this image.
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
N=${N:-2}
[[ $N =~ ^[0-9]+$ && $N -ge 2 && $N -le 32 ]]
defs=()
out="$B/platform-rtl-$N"
case ${MC_CPU:-extended} in
    standard) defs+=(-DMC_STANDARD); out="$out-standard" ;;
    extended) ;;
    *) echo "Invalid MC_CPU" >&2; exit 2 ;;
esac
mkdir -p "$out"
iverilog -g2012 -s l2_tb -o "$out/l2bench" rtl/l2.sv sim/l2_tb.sv
vvp "$out/l2bench"
verilator --cc --exe --top-module mc_soc -Irtl -DMC_HP0 "${defs[@]}" -GN="$N" -GPA=30 \
    -O3 -CFLAGS "-O3 -DMC_HP0" --Mdir "$out" rtl/*.sv "$MC/sim/main.cpp"
if [[ -f "$out/Vmc_soc__ALL.a" ]]; then unlink "$out/Vmc_soc__ALL.a"; fi
make -C "$out" -f Vmc_soc.mk -j"$J" OPT_FAST=-O3
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
    -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,sw/bare.ld \
    -DHARTS="$N" -DROUNDS="${RECALL_ROUNDS:-64}" sw/recall.S -o "$out/recall.elf"
${CROSS_COMPILE}objcopy -O binary "$out/recall.elf" "$out/recall.bin"
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
    -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,sw/bare.ld \
    -DHARTS="$N" "${defs[@]}" sim/page_zero.S -o "$out/zero.elf"
${CROSS_COMPILE}objcopy -O binary "$out/zero.elf" "$out/zero.bin"
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
    -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,sw/bare.ld \
    -DHARTS="$N" sim/rfence.S -o "$out/rfence.elf"
${CROSS_COMPILE}objcopy -O binary "$out/rfence.elf" "$out/rfence.bin"
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
    -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,sw/bare.ld \
    -DHARTS="$N" sim/first_pte.S -o "$out/first_pte.elf"
${CROSS_COMPILE}objcopy -O binary "$out/first_pte.elf" "$out/first_pte.bin"
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
    -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,sw/bare.ld \
    -DHARTS="$N" sim/sum.S -o "$out/sum.elf"
${CROSS_COMPILE}objcopy -O binary "$out/sum.elf" "$out/sum.bin"
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
    -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,sw/bare.ld \
    sim/code_sync.S -o "$out/code_sync.elf"
${CROSS_COMPILE}objcopy -O binary "$out/code_sync.elf" "$out/code_sync.bin"
for seed in 3 19 313; do
    LATENCY=1 LATENCY_SPREAD=107 LATENCY_SEED="$seed" CYCLES=3000000 \
        "$out/Vmc_soc" +fast_counts "0x80000000:$out/code_sync.bin" | tee "$out/code_sync-$seed.log"
    grep -q 'CODE SYNC PASS' "$out/code_sync-$seed.log"
    LATENCY=1 LATENCY_SPREAD=55 LATENCY_SEED="$seed" CYCLES=4500000 \
        "$out/Vmc_soc" "0x80000000:$out/sum.bin" | tee "$out/sum-$seed.log"
    grep -q 'SUM MXR PASS' "$out/sum-$seed.log"
    LATENCY=1 LATENCY_SPREAD=107 LATENCY_SEED="$seed" CYCLES=3000000 \
        "$out/Vmc_soc" "0x80000000:$out/first_pte.bin" | tee "$out/first_pte-$seed.log"
    grep -q 'FIRST PTE PASS' "$out/first_pte-$seed.log"
    LATENCY=1 LATENCY_SPREAD=55 LATENCY_SEED="$seed" CYCLES=3000000 \
        "$out/Vmc_soc" +check_fetch "0x80000000:$out/rfence.bin" | tee "$out/rfence-$seed.log"
    grep -q 'MASKED RFENCE PASS' "$out/rfence-$seed.log"
    LATENCY=1 LATENCY_SPREAD=55 LATENCY_SEED="$seed" CYCLES=160000000 \
        "$out/Vmc_soc" +check_pair +check_ahead "0x80000000:$out/recall.bin"
    LATENCY=1 LATENCY_SPREAD=107 LATENCY_SEED="$seed" CYCLES=30000000 \
        "$out/Vmc_soc" "0x80000000:$out/zero.bin"
done
