#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Extract a relocatable C or C++ kit. Both hosts link against the same RV32 sysroot.
set -euo pipefail
export LC_ALL=C
lab=$(realpath "${1:?build directory}")
mode=${2:?ps or pl}
out=$(realpath -m "${3:?fresh output directory}")
lang=${4:-c}
t=riscv32-linux-musl
v=14.3.0
gx=gcc/$t/$v
x=$lab/cross
[[ $lang == c || $lang == cxx ]]
case "$mode" in
  pl) g=${MC_NATIVE:-$lab/native}; b=$g; p=; sys=$out; mk=$lab/make-obj/make ;;
  ps) g=${MC_ARM:-$lab/ps-cross}; b=$lab/ps-binutils; p=$t-; sys=$out/$t; mk=$lab/make-arm/make ;;
  *) exit 2 ;;
esac
test ! -e "$out"
mkdir -p "$out/bin" "$out/libexec/$gx" "$out/lib/$gx" "$sys/lib" "$sys/include" "$sys/usr"
ln -s ../include "$sys/usr/include"
ln -s ../lib "$sys/usr/lib"
# Keep the binutils links GCC searches relative to its install prefix.
for cmd in as ld ar ranlib nm objcopy objdump strip readelf size; do
    install -m755 "$b/bin/$p$cmd" "$out/bin/$p$cmd"
done
if [[ $mode == ps ]]; then
    mkdir -p "$sys/bin"
    for cmd in as ld ar ranlib nm objcopy objdump strip readelf; do
        ln -s "../../bin/$p$cmd" "$sys/bin/$cmd"
    done
fi
install -m755 "$mk" "$out/bin/make"
install -m755 "$g/bin/${p}gcc" "$out/bin/${p}gcc"
ln -s "${p}gcc" "$out/bin/${p}cc"
install -m755 "$g/libexec/$gx"/{cc1,collect2} "$out/libexec/$gx/"
cp -a "$x/lib/$gx"/{include,include-fixed,*.o,*.a} "$out/lib/$gx/"
# Only target libraries and headers from the x86 cross build are used.
for d in "$x/$t/include/"*; do
    if [[ $lang == c && ${d##*/} == c++ ]]; then continue; fi
    cp -a "$d" "$sys/include/"
done
cp -a "$x/$t/lib"/{*.o,*.spec,libc.a,libcrypt.a,libdl.a,libm.a,libpthread.a,libresolv.a,librt.a,libutil.a,libxnet.a,libatomic.a,libgomp.a,libssp*.a} "$sys/lib/"
if [[ $lang == cxx ]]; then
    install -m755 "$g/bin/${p}g++" "$out/bin/${p}g++"
    ln -s "${p}g++" "$out/bin/${p}c++"
    install -m755 "$g/libexec/$gx/cc1plus" "$out/libexec/$gx/"
    cp -a "$x/$t/lib"/{libstdc++*.a,libsupc++.a} "$sys/lib/"
fi
for a in "$sys/lib/"*.a "$out/lib/$gx/"*.a; do
    if [[ $(stat -c %s "$a") -gt 8 ]]; then "$x/bin/$t-strip" -g -D "$a"; fi
done
for exe in "$out"/bin/* "$out/libexec/$gx/"*; do
    dyn=$(readelf -l "$exe")
    if grep -q 'Requesting program interpreter' <<< "$dyn"; then
        echo "nonstatic executable $exe" >&2; exit 1
    fi
    if [[ $mode == pl ]]; then
        readelf -h "$exe" | grep -q 'Flags:.*0x4, double-float ABI'
    else
        readelf -h "$exe" | grep -q 'Machine:.*ARM'
    fi
done
du -sh "$out"
