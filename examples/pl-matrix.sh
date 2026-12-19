#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Alternate the two team sizes on an otherwise idle, 26-hart PL.
set -eu
[ "$(uname -m)" = riscv32 ] && [ "$(cat /sys/devices/system/cpu/online)" = 0-25 ] ||
    { echo 'This comparison needs a 26-core RV32 system' >&2; exit 2; }
exe=${1:-mcgemm}
calls=${2:-4}
case "$calls" in 1|4) ;; *) echo 'choose 1 (one-shot) or 4 (reuse)' >&2; exit 2;; esac
test "$#" -le 2
path=$(command -v "$exe")
echo "PL matrix $(uname -r) $(hostname)"
echo "PLAN calls=$calls boot=$(cat /proc/sys/kernel/random/boot_id)"
grep Cpus_allowed_list /proc/self/status
if test -r /sys/module/fair/parameters/mc_spread; then
    echo "SPREAD=$(cat /sys/module/fair/parameters/mc_spread)"
fi
if test -r /proc/device-tree/cpus/timebase-frequency; then
    hz=$(od -An -tx1 /proc/device-tree/cpus/timebase-frequency | tr -d ' \n')
    echo "TIMEBASE=$hz"
fi
sha256sum "$path"
cat /proc/cmdline
head -4 /proc/meminfo
"$path" test
for n in 104 416 512; do
    for round in 1 2 3 4 5 6; do
        if [ "$((round%2))" = 1 ]; then set -- 13 26; else set -- 26 13; fi
        for h in "$@"; do
            echo "round=$round n=$n h=$h"
            "$path" "$n" "$n" "$n" "$h" "$calls"
        done
    done
done
echo 'PL matrix complete'
