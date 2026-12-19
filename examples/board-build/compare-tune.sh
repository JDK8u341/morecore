#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Workstation preparation only. Measure these static binaries on the PL.
set -euo pipefail
export LC_ALL=C
root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
src=$(realpath "${1:?Lua 5.4.8 archive}")
data=$(realpath "${2:?Optdigits reference directory}")
out=$(realpath -m "${3:?new comparison directory}")
prefix=${CROSS_COMPILE:-riscv32-linux-musl-}
cc=${prefix}gcc
alignment=${MC_TUNE_ALIGN:-default}
case "$alignment" in default|32) ;; *) echo 'MC_TUNE_ALIGN must be default or 32' >&2; exit 2;; esac
extra=()
if [[ -n ${MC_GCC_PREFIX:-} ]]; then extra=(-B"$(realpath "$MC_GCC_PREFIX")/"); fi
test "$("$cc" -dumpmachine)" = riscv32-linux-musl
test "$("$cc" -dumpfullversion)" = 14.3.0
test "$(sha256sum <"$src" | cut -d' ' -f1)" = 4f18ddae154e793e46eeab727c59ef1c0c0c2b744e7b94219710d76f530629ae
(cd "$data"; sha256sum --strict -c - <<'EOF'
a88fcce34a8912ee99fb04893ce831c603fcf73799df3c49e93ec05a736beef2  digits.dat
358a8b5ea615a4f5b39a3810be54c058f77aff19da231cf673369a9ccab82a0a  expected.dat
EOF
)
mkdir "$out"
mkdir "$out/guest"
g=$out/guest
cp "$data"/{digits.dat,expected.dat} "$g/"
cp examples/board-build/{workload.lua,pl-tune.sh} "$g/"
sha256sum "$("$cc" "${extra[@]}" -print-prog-name=cc1)" > "$out/compiler.sha256"
flags=(-march=rv32imafd_zicsr_zifencei -mabi=ilp32d -static)
"$cc" -O2 "${flags[@]}" examples/board-build/wall.c -o "$g/wall"
for opt in O2 O3; do
    for tune in rocket morecore; do
        id=$opt-$tune
        dir=$out/$id
        mkdir "$dir"
        tar --no-same-owner --strip-components=2 -xf "$src" -C "$dir" lua-5.4.8/src
        opts=("${extra[@]}" "${flags[@]}" "-$opt" "-mtune=$tune")
        if [[ $tune == morecore && $alignment == 32 ]]; then opts+=(-falign-functions=32); fi
        printf '%s %s\n' "$id" "${opts[*]}" >>"$out/flags.txt"
        make -s -C "$dir" -j"${JOBS:-2}" CC="$cc -std=gnu99" \
            "CFLAGS=${opts[*]} -DLUA_COMPAT_5_3 -DLUA_USE_POSIX" "LDFLAGS=-static" \
            "AR=${prefix}ar rcs" "RANLIB=${prefix}ranlib" all
        cp "$dir/lua" "$g/lua-$id"
        "$cc" "${opts[@]}" -pthread -Isw sw/mcgemm.c sw/mc_gemm.c -o "$g/gemm-$id"
        "$cc" "${opts[@]}" -pthread -DMC_CHUNK=7 examples/digit-search/knn.c -o "$g/knn-$id"
        for app in lua gemm knn; do
            "${prefix}size" "$g/$app-$id" | tail -1 >>"$out/sizes.txt"
            "${prefix}strip" "$g/$app-$id"
            "${prefix}readelf" -h "$g/$app-$id" | grep -q '0x4, double-float ABI'
        done
        (cd "$g"; qemu-riscv32 "./lua-$id" workload.lua >"$dir/result")
        test "$(sha256sum <"$dir/result" | cut -d' ' -f1)" = b7bb4960f2c837ec30217033c84516b5268a0def28e4ccd85b6bbe208e4f8b38
        cmp "$out/O2-rocket/result" "$dir/result"
    done
done
(cd "$g"; sha256sum -- digits.dat expected.dat workload.lua wall lua-* gemm-* knn-* > SHA256SUMS)
cat "$out/sizes.txt"
sha256sum "$out/O2-rocket/result"
tar -C "$g" -czf "$out/guest.tgz" .
