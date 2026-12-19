#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Compare the host fallback and the RV32 kernel against independent references.
set -euo pipefail
export MC_BUILD=${MC_BUILD:-$HOME/mc-platform} MC_ABI=ilp32d
source "$(dirname "$0")/env.sh"
cd "$MC"
tmp=$(mktemp -d "$B/gemm-check.XXXXXXXX")
trap 'if [[ "$tmp" == "$B"/gemm-check.???????? ]]; then rm -rf -- "$tmp"; fi' EXIT
mapfile -t cpus < <(python3 -c 'import os; print(*sorted(os.sched_getaffinity(0))[:3], sep="\n")')
common=(-Wall -Wextra -Werror -pthread -Isw)
inject=(-DMC_TEST_CREATE_FAILURE -Wl,--wrap=pthread_create)
src=(sim/gemm_plans.c sw/mc_gemm.c)
gcc -O2 -g -no-pie -fsanitize=address,undefined "${common[@]}" "${inject[@]}" "${src[@]}" -o "$tmp/host"
timeout 90 "$tmp/host"
timeout 90 taskset -c "${cpus[0]}" "$tmp/host"
if ((${#cpus[@]} > 2)); then
    timeout 90 taskset -c "${cpus[0]},${cpus[2]}" "$tmp/host"
fi
bash scripts/gemm_thread.sh "$tmp/thread.o"
for variant in stock private; do
    extra=()
    if [[ $variant == private ]]; then extra+=("$tmp/thread.o"); fi
    "$B/bin/mc-gcc" -O3 "${common[@]}" "${inject[@]}" "${src[@]}" "${extra[@]}" -o "$tmp/rv32"
    timeout 120 qemu-riscv32 "$tmp/rv32"
    timeout 120 taskset -c "${cpus[0]}" qemu-riscv32 "$tmp/rv32"
done
"$B/bin/mc-gcc" -O3 "${common[@]}" sw/mcgemm.c sw/mc_gemm.c "$tmp/thread.o" -o "$tmp/mcgemm"
timeout 120 qemu-riscv32 "$tmp/mcgemm" test
for spec in '32 16 32 1' '128 31 128 13' '416 416 416 26' '512 512 512 26' \
            '104 104 104 auto' '31 517 149 auto'; do
    read -r m k n workers <<<"$spec"
    timeout 120 qemu-riscv32 "$tmp/mcgemm" "$m" "$k" "$n" "$workers" 2
done
timeout 120 taskset -c "${cpus[0]}" qemu-riscv32 "$tmp/mcgemm" 128 129 143 auto 2 |
    grep 'GEMM PASS .*workers=1 '
if qemu-riscv32 "$tmp/mcgemm" 4 4 4 0 >/dev/null 2>&1; then
    echo "An explicit zero is not a valid team size" >&2
    exit 1
fi
echo "Host and RV32 GEMM regressions PASS"
