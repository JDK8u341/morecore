#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Run inside PL Linux in the directory holding the reference data.
set -eu
[ "$(uname -m)" = riscv32 ] && [ "$(cat /sys/devices/system/cpu/online)" = 0-25 ] ||
    { echo 'This comparison needs a 26-core RV32 system' >&2; exit 2; }
knn=${1:-./knn}
wall=${2:-wall}
test -x "$knn"
command -v "$wall" >/dev/null
echo "PL search $(uname -r) $(hostname)"
echo "MC_PIN=${MC_PIN:-0}"
sha256sum "$knn" digits.dat expected.dat
cat /proc/cmdline
grep Cpus_allowed_list /proc/self/status
for t in 1 8 13 16 20 26 26 20 16 13 8 1; do
    if test "$t" -eq 1; then n=1; else n=5; fi
    for k in tile query; do
        "$wall" "all-$k-$t" "$knn" "$k" "$t" 1797 "$n"
    done
done
for t in 1 8 13 16 20 26; do
    "$wall" "single-tile-$t" "$knn" tile "$t" 1 100
done
echo 'PL search complete'
