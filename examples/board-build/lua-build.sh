#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Run in a private copy of the official Lua 5.4.8 src directory.
set -eu
jobs=${1:?jobs}
kind=${2:?full, edit or noop}
opt=${3:-O2}
profile=${4:-base}
case "$jobs" in ''|*[!0-9]*|0) exit 2;; esac
case "$opt" in O0|O1|O2|Os|Og) ;; *) exit 2;; esac
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
prefix=${CROSS_COMPILE:-}
wall=${WALL:-$here/wall}
make=${MAKE:-make}
run=${RUNNER:-}
build=${BUILDER:-$make}
export LC_ALL=C
unset MAKEFLAGS MFLAGS
test -f lbaselib.c && test -f Makefile && grep -q 'LUA_VERSION_RELEASE.*"8"' lua.h
if [ "$kind" = full ]; then
    # Clean outside the timed interval, then verify every translation unit is absent.
    "$make" -s clean
    test "$(find . -maxdepth 1 -name '*.o' | wc -l)" -eq 0
    sed -i 's/lua_pushliteral(L, LUA_VERSION " +MC");/lua_pushliteral(L, LUA_VERSION);/' lbaselib.c
    grep -Fq 'lua_pushliteral(L, LUA_VERSION);' lbaselib.c
elif [ "$kind" = edit ]; then
    test -f lua && test -f luac && test -f lbaselib.o
    grep -Fq 'lua_pushliteral(L, LUA_VERSION);' lbaselib.c
    sed -i 's/lua_pushliteral(L, LUA_VERSION);/lua_pushliteral(L, LUA_VERSION " +MC");/' lbaselib.c
    grep -Fq 'lua_pushliteral(L, LUA_VERSION " +MC");' lbaselib.c
    if ! test lbaselib.c -nt lbaselib.o; then sleep 1; touch lbaselib.c; fi
elif [ "$kind" = noop ]; then
    test -f lua && test -f luac
else exit 2
fi
expected='Lua 5.4'
if grep -Fq 'lua_pushliteral(L, LUA_VERSION " +MC");' lbaselib.c; then expected='Lua 5.4 +MC'; fi
cc="${CC:-${prefix}gcc} -std=gnu99"
flags="-$opt -Wall -Wextra -DLUA_COMPAT_5_3 -DLUA_USE_POSIX"
set --
case "$profile" in
    base) ;;
    pipe) flags="$flags -pipe";;
    order) set -- lvm.o lparser.o lcode.o lstrlib.o lapi.o lgc.o ltable.o ldebug.o;;
    fast) flags="$flags -pipe"; set -- lvm.o lparser.o lcode.o lstrlib.o lapi.o lgc.o ltable.o ldebug.o;;
    *) exit 2;;
esac
tag="${SITE:-local}-$kind-j$jobs-$opt-$profile"
# The stdout log lets us independently audit actual invocations.
log=build-"$tag".log
if ! "$wall" "$tag" "$build" -j"$jobs" "$@" all "CC=$cc" "CFLAGS=$flags" \
    'LDFLAGS=-static' "AR=${prefix}ar rcs" "RANLIB=${prefix}ranlib" >"$log" 2>&1; then
    tail -30 "$log" >&2
    exit 1
fi
grep '^WALL ' "$log"
c=$(grep -c ' -c ' "$log" || :)
links=$(grep -c ' -o lua[c]* ' "$log" || :)
case "$kind:$c:$links" in
    full:34:2|edit:1:2|noop:0:0) ;;
    *) echo "Unexpected command counts $kind:$c:$links" >&2; tail -10 "$log" >&2; exit 1;;
esac
case "$profile:$kind" in
    order:full|fast:full) grep ' -c ' "$log" | head -1 | grep -q 'lvm\.c';;
esac
if [ "$kind" = edit ]; then grep ' -c ' "$log" | grep -q 'lbaselib\.c'; fi
test -s lua && test -s luac && test -s liblua.a
# Optional emulation for the workstation. The ARM host can check on the PL instead.
if test "$run" != skip; then
    echo 'local n=0 for k=1,1000 do n=n+k end assert(n==500500) print(_VERSION)' > check.lua
    $run ./luac -o check.luac check.lua
    got=$($run ./lua check.luac)
    test "$got" = "$expected"
    echo "EXEC tag=$tag version=$got"
fi
echo "BUILD tag=$tag cc_count=$c links=$links lua=$(sha256sum lua | cut -d' ' -f1) luac=$(sha256sum luac | cut -d' ' -f1)"
