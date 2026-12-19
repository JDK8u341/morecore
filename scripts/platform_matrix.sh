#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# After N=26 scripts/platform_rtl.sh. Simulated local DDR, no ARM or Linux.
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
N=${N:-26}
size=${1:-208}
shift || true
if (( $# == 0 )); then set -- 13 26; fi
[[ $N =~ ^[0-9]+$ && $N -gt 0 && $N -le 32 ]]
[[ $size =~ ^[1-9][0-9]*$ && $size -ge 4 && $size -le 1024 && $((size%4)) == 0 ]]
suffix=
case ${MC_CPU:-extended} in
    standard)
        [[ ${MC_DOT16:-0} == 0 ]] || { echo "DOT16 requires MC_CPU=extended" >&2; exit 2; }
        suffix=-standard ;;
    extended) ;;
    *) echo "Invalid MC_CPU" >&2; exit 2 ;;
esac
sim=${MC_SIM:-$B/platform-rtl-$N$suffix/Vmc_soc}
test -x "$sim" || { echo "First run N=$N bash scripts/platform_rtl.sh" >&2; exit 1; }
work=$(mktemp -d "$B/matrix-$N.XXXXXXXX")
gcc -Wall -Wextra -Werror -std=gnu11 -O3 -Isw sim/matrix_rtl.c -o "$work/generate"
cc=${CROSS_COMPILE}gcc
"$cc" -std=gnu11 -Wall -Wextra -Werror -O3 -fomit-frame-pointer -static -ffreestanding \
    -DMC_BARE_MATRIX -nostdlib -nostdinc -fno-pic -mno-relax -msmall-data-limit=0 -mabi=ilp32 \
    -march=rv32ima_zicsr_zifencei -isystem "$B/sysrootd/include" -isystem "$("$cc" -print-file-name=include)" -Isw \
    -Wl,--build-id=none,-T,sw/bare.ld sim/matrix_boot.S sim/matrix_rtl.c sw/mc_matmul.c \
    -o "$work/test.elf"
${CROSS_COMPILE}objcopy -O binary "$work/test.elf" "$work/test.bin"
cd "$work"
for h in "$@"; do
    [[ $h =~ ^[1-9][0-9]*$ && $h -le $N ]]
    echo "N=$N harts=$h n=$size dot16=${MC_DOT16:-0}"
    ./generate "$size" "$h"
    LATENCY=${LATENCY:-8} LATENCY_SPREAD=${LATENCY_SPREAD:-30} LATENCY_SEED=${LATENCY_SEED:-39} \
        CYCLES=${CYCLES:-60000000} "$sim" 0x80000000:test.bin 0x80800000:task.bin \
        0x81000000:input.bin 0x82000000:output.bin | tee "$h.log"
    grep -q 'MATRIX PASS cycles=' "$h.log"
done
