#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Compare the automatic team against a forced full team on the same board.
set -eu
test "$(uname -m)" = riscv32
test "$(cat /sys/devices/system/cpu/online)" = 0-25
path=$(command -v "${1:-mcgemm}")
echo "PL AUTO boot=$(cat /proc/sys/kernel/random/boot_id)"
grep Cpus_allowed_list /proc/self/status
sha256sum "$path"
for calls in 1 4; do
    for n in 64 104 160 208 256 320 384 416 512; do
        for r in 1 2 3 4; do
            if [ "$((r%2))" = 1 ]; then set -- auto 26; else set -- 26 auto; fi
            for h in "$@"; do
                echo "AUTO calls=$calls n=$n round=$r mode=$h"
                "$path" "$n" "$n" "$n" "$h" "$calls"
            done
        done
    done
done
echo 'PL AUTO complete'
