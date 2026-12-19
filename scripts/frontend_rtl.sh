#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Run identical RV32 programs in two separately built RTL models.
# The same memory model, seed and latency apply to both sides.
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
ref=$(realpath "${1:?baseline Vmc_soc}")
dut=$(realpath "${2:?candidate Vmc_soc}")
test -x "$ref" && test -x "$dut"
[[ "$ref" != "$dut" ]]
work=$(mktemp -d "$B/frontend.XXXXXXXX")
trap 'rm -f -- "$work"/{code.bin,code.elf,output}; rmdir "$work"' EXIT
sha256sum "$ref" "$dut"
export CYCLES=8000000
for program in rfence sum frontend alternate; do
    source_file=sim/$program.S
    defs=()
    if [[ $program == alternate ]]; then
        source_file=sim/frontend.S
        defs=(-DALTERNATE -DLINES=16)
    fi
    for n in ${HARTS:-1 4 8 13 26}; do
        [[ "$n" =~ ^[1-9][0-9]*$ && $n -le 32 ]]
        if [[ "$program" = rfence && $n -lt 2 ]]; then continue; fi
        "${CROSS_COMPILE}gcc" -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
            -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,sw/bare.ld \
            -DHARTS="$n" "${defs[@]}" "$source_file" -o "$work/code.elf"
        "${CROSS_COMPILE}objcopy" -O binary "$work/code.elf" "$work/code.bin"
        sha256sum "$work/code.bin"
        for seed in ${SEEDS:-3 19 313}; do
            export LATENCY=1 LATENCY_SEED="$seed" LATENCY_SPREAD=55
            for version in reference candidate; do
                exe=$ref
                if [[ $version = candidate ]]; then exe=$dut; fi
                "$exe" "0x80000000:$work/code.bin" >"$work/output" 2>&1 || {
                    cat "$work/output" >&2; exit 1;
                }
                grep -q '^\(MASKED RFENCE\|SUM MXR\|FRONTEND\) PASS$' "$work/output"
                result=$(grep '^t=' "$work/output" | tail -1)
                [[ $result == *"online=$(printf '%04x' $(((1<<n)-1))) "* ]]
                echo "$program harts=$n seed=$seed $version $result"
            done
        done
    done
done
