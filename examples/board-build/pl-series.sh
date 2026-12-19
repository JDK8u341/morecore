#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Run on PL Linux. Keep all source copies, logs and products in a new directory.
set -eu
[ "$(uname -m)" = riscv32 ] || { echo "Run this inside PL Linux" >&2; exit 2; }
kit=$(CDPATH= cd -- "${1:?native kit directory}" && pwd)
src=${2:?Lua 5.4.8 source archive}
dest=${3:?new result directory}
jobs=${4:-4}
count=${5:-3}
order=${6:-order}
for value in "$jobs" "$count"; do
    case "$value" in ''|*[!0-9]*|0*) exit 2 ;; esac
    test "$value" -le 32
done
case "$order" in base|order|pipe|fast) ;; *) exit 2 ;; esac
test -f "$src"
test -x "$kit/bin/pl-lua.sh"
expected=4f18ddae154e793e46eeab727c59ef1c0c0c2b744e7b94219710d76f530629ae
test "$(sha256sum <"$src" | cut -d' ' -f1)" = "$expected"
mkdir -m 700 "$dest"
dest=$(CDPATH= cd -- "$dest" && pwd)
export LC_ALL=C
unset GCC_EXEC_PREFIX COMPILER_PATH CROSS_COMPILE WALL
cc1=$("$kit/bin/gcc" -print-prog-name=cc1)
test -x "$cc1"
{
    echo "SERIES jobs=$jobs runs=$count opt=O2 profile=$order cache=off"
    uname -a
    cat /proc/cmdline
    if test -r /proc/device-tree/cpus/timebase-frequency && test -c /dev/mcshm; then
        hz=$(od -An -tx1 /proc/device-tree/cpus/timebase-frequency | tr -d ' \n')
        echo "TARGET timebase_hex=$hz spread=$(cat /sys/module/fair/parameters/mc_spread) boot=$(cat /proc/sys/kernel/random/boot_id)"
        mcbuf status
    fi
    sha256sum "$kit/bin/gcc" "$cc1" "$kit/bin/as" "$kit/bin/ld" "$kit/bin/make"
    echo "LUA $expected"
    df -k "$dest"
} >"$dest/identity.log"
cat "$dest/identity.log"
i=1
while [ "$i" -le "$count" ]; do
    dir=$dest/run-$i
    mkdir -m 700 "$dir"
    tar xzf "$src" -C "$dir"
    echo "RUN $i"
    echo "RUN_ID $(cat /proc/sys/kernel/random/uuid)"
    date -u
    if ! SITE="pl-r$i" "$kit/bin/pl-lua.sh" "$kit" "$jobs" O2 "$order" off \
        "$dir/lua-5.4.8/src" >"$dir/result.log" 2>&1; then
        cat "$dir/result.log" >&2
        exit 1
    fi
    cat "$dir/result.log"
    i=$((i+1))
done
echo "SERIES PASS runs=$count"
