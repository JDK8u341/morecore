#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Each client has one outstanding search. Capture the output to a local
# file, then retrieve it after the run to keep SSH traffic out of the test.
set -eu
test "$(uname -m)" = riscv32
test "$(cat /sys/devices/system/cpu/online)" = 0-25
test "$(cat /sys/module/fair/parameters/mc_spread)" = N
export LC_ALL=C MC_PIN=1
echo "PL clients $(uname -r) $(cat /proc/sys/kernel/random/boot_id)"
grep Cpus_allowed_list /proc/self/status
sha256sum ./interactive digits.dat expected.dat
for n in 1 4 8 13 26 26 13 8 4 1; do
    ./interactive "$n"
done
echo 'PL clients complete'
