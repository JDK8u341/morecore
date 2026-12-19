#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
test "$(uname -m)" = riscv32
test "$(cat /sys/devices/system/cpu/online)" = 0-25
export LC_ALL=C MC_PIN=1
echo "PL TUNE $(uname -r) $(hostname) $(cat /proc/sys/kernel/random/boot_id)"
cat /proc/cmdline
cat /sys/module/fair/parameters/mc_spread
sha256sum -c SHA256SUMS >/dev/null
sha256sum -c - >/dev/null <<'EOF'
a88fcce34a8912ee99fb04893ce831c603fcf73799df3c49e93ec05a736beef2  digits.dat
358a8b5ea615a4f5b39a3810be54c058f77aff19da231cf673369a9ccab82a0a  expected.dat
EOF
cat SHA256SUMS
result=$(mktemp /tmp/tune.XXXXXXXX)
trap 'rm -f "$result"' EXIT
for opt in O2 O3; do
    for r in 1 2 3 4 5 6; do
        if test "$((r%2))" = 1; then set -- rocket morecore; else set -- morecore rocket; fi
        for tune in "$@"; do
            id=$opt-$tune
            ./wall "lua-$id-$r" "./lua-$id" workload.lua >"$result"
            hash=$(sed '/^WALL /d' "$result" | sha256sum | cut -d' ' -f1)
            test "$hash" = b7bb4960f2c837ec30217033c84516b5268a0def28e4ccd85b6bbe208e4f8b38
            echo "CSV PASS $hash"
            grep '^WALL ' "$result"
            ./wall "gemm-$id-$r" "./gemm-$id" 416 416 416 26 3
            ./wall "knn-$id-$r" "./knn-$id" query 16 1797 3
        done
    done
done
echo 'PL TUNE PASS'
