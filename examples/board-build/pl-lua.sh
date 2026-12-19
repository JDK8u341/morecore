#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Execute ONLY on a PL running MoreCore OS or standard RV32 Linux.
# Use a private copy of lua-5.4.8/src. This benchmark modifies lbaselib.c.
set -eu
[ "$(uname -m)" = riscv32 ] || { echo "Run inside PL Linux (riscv32)" >&2; exit 2; }
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
kit=$(CDPATH= cd -- "${1:?path to native toolchain}" && pwd)
jobs=${2:-4}
opt=${3:-O2}
profile=${4:-order}
cache=${5:-off}
cd "${6:?private Lua 5.4.8 src copy}"
case "$jobs" in ""|*[!0-9]*|0) exit 2 ;; esac
case "$opt" in O0|O1|Og|Os|O2) ;; *) exit 2 ;; esac
case "$profile" in base|order|pipe|fast) ;; *) exit 2 ;; esac
test -f lua.h && test -f lbaselib.c && test -f Makefile
test -x "$kit/bin/make" && test -x "$kit/bin/gcc" && test -x "$kit/bin/as" && test -x "$kit/bin/ld"
unset CROSS_COMPILE MAKEFLAGS MFLAGS MAKELEVEL GNUMAKEFLAGS MAKEFILES GCC_EXEC_PREFIX COMPILER_PATH \
    LIBRARY_PATH CCACHE_PREFIX CCACHE_PREFIX_CPP RUNNER CC CXX LD AS AR MAKE BUILDER \
    CFLAGS CPPFLAGS CXXFLAGS LDFLAGS MYCFLAGS MYLDFLAGS MYLIBS MYOBJS CCACHE_RECACHE CCACHE_DISABLE
export LC_ALL=C PATH="$kit/bin:/bin:/sbin:/usr/bin" TMPDIR="$PWD"
export WALL="${WALL:-$here/wall}"
test -x "$WALL"
test "$(gcc -dumpmachine)" = riscv32-linux-musl
test "$(gcc -dumpfullversion)" = 14.3.0
for program in make gcc as ld ar ranlib; do
    test "$(command -v "$program")" = "$kit/bin/$program"
done
test -x "$(gcc -print-prog-name=cc1)"
printf 'PL host=%s arch=%s kernel=%s cpus=%s compiler=%s jobs=%s cache=%s\n' \
    "$(hostname)" "$(uname -m)" "$(uname -r)" "$(cat /sys/devices/system/cpu/online)" "$(command -v gcc)" "$jobs" "$cache"
cat /proc/cmdline
df -k .
grep -E '^(MemTotal|MemAvailable|SwapTotal):' /proc/meminfo
prefix=${SITE:-pl}
case "$prefix" in ""|*[!a-zA-Z0-9_-]*) exit 2 ;; esac
run_build() {
    export SITE="$prefix-$1"
    "$here/lua-build.sh" "$jobs" "$2" "$opt" "$profile"
    if test "$opt" = O2; then
        lua=d9affc3a6dd3bc084c7219f73f7c4e21e6524f5ee3138fa58b989d8d45e5e56a
        if test "$2" != full; then lua=60769f760541805addb6b73104768a65b943d6dac4e51d0cbb95adec9a718283; fi
        printf '%s  lua\n%s  luac\n' "$lua" e08d41f2aebec3e6bc571302416184a900ac0a509dc35b4e064f249344c176bf | sha256sum -c -
    fi
}
case "$cache" in
    off) run_build uncached full ;;
    cold)
        export MC_CACHE=1 MC_CACHE_DIR="$PWD/.pl-cache"
        export CCACHE_DIR="$MC_CACHE_DIR" BUILDER="$kit/bin/mc-make"
        test -x "$BUILDER" && test -x "$kit/bin/ccache"
        mkdir -m700 "$MC_CACHE_DIR" || { echo "Use a fresh private source copy" >&2; exit 2; }
        run_build cold full
        ccache -s
        run_build warm full
        ccache -s
        ;;
    *) echo "Use off or cold" >&2; exit 2 ;;
esac
run_build "$cache" edit
run_build "$cache" noop
if test "$cache" = cold; then ccache -s; fi
echo 'PL_LUA PASS'
