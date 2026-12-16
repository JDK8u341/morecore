#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
mkdir -p "$B/bench"
# Rename the public symbols so that the reference harness and the C
# runtime cannot accidentally call the routines under test.
"$B/bin/mc-gcc" -O2 -mrelax -c -Dstrcmp=mc_strcmp -Dstrcpy=mc_strcpy \
    -Dmemcpy=mc_memcpy sw/dhry/strings.S -o "$B/bench/strings-test.o"
"$B/bin/mc-gcc" -O2 -mrelax -Wl,--relax -fno-builtin "$B/bench/strings-test.o" \
    sim/string_check.c -o "$B/bench/strings-test"
qemu-riscv32 "$B/bench/strings-test"
