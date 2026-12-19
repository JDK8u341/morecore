#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build the PL-native C and C++ compilers with a selectable MoreCore backend.
# Keep the baseline sources, compilers, ABI, target libraries and default tune.
set -euo pipefail
export LC_ALL=C MAKEINFO=true
here=$(cd "$(dirname "$0")" && pwd)
lab=$(realpath "${1:?prepared compiler workspace}")
base=$lab/musl-cross-make-master
export PATH="$lab/cross/bin:/usr/local/bin:/usr/bin:/bin"
unset ARCH CROSS_COMPILE CFLAGS CXXFLAGS LDFLAGS CC CXX HOST NATIVE MAKEFLAGS MFLAGS
t=riscv32-linux-musl
v=14.3.0
jobs=${JOBS:-3}
[[ $jobs =~ ^[1-9][0-9]*$ && $lab != *" "* ]]
out=$lab/pl-tune
dir=build/pl-tune/$t
tree=gcc-$v-morecore
patch=$here/gcc-$v-morecore.patch
cd "$base"
test -x "$lab/cross/bin/$t-g++"
test -s "$patch"
test ! -e "$dir" && test ! -e "$out" && test ! -e "$tree" || {
    echo "Use a fresh tune build directory" >&2
    exit 2
}
mkdir "$tree"
(
    cd "$tree"
    ../cowpatch.sh -I "../gcc-$v.orig"
    cat ../patches/gcc-"$v"/* "$patch" | ../cowpatch.sh -p1
    test -s gcc/config/riscv/morecore.md
    sha256sum "$patch" | cut -d' ' -f1 > .morecore-sha256
)
make NATIVE=1 HOST="$t" BUILD_DIR="$dir" "$dir/config.mak" "$dir/Makefile"
cd "$dir"
conf='--disable-nls --disable-shared --disable-werror CFLAGS="-O2 -g0 -ffunction-sections -fdata-sections" CXXFLAGS="-O2 -g0 -ffunction-sections -fdata-sections" LDFLAGS="-static -s -Wl,--gc-sections"'
make -j"$jobs" NATIVE=1 HOST="$t" SYSROOT=/ COMMON_CONFIG="$conf" \
    GCC_SRCDIR="../../../$tree" TOOLCHAIN_CONFIG="--enable-languages=c,c++" \
    OUTPUT="$out" obj_gcc/gcc/.lc_built
make -C obj_gcc -j"$jobs" DESTDIR="$out" MULTILIB_OSDIRNAMES= INFO_DEPS= infodir= \
    ac_cv_prog_lex_root=lex.yy MAKEINFO=false install-gcc
for f in "$out"/bin/{gcc,g++} "$out"/libexec/gcc/$t/$v/{cc1,cc1plus,collect2}; do
    test -x "$f"
    readelf -h "$f" | grep '0x4, double-float ABI'
    sha256sum "$f"
done
cp "$base/$tree/.morecore-sha256" "$out/.morecore-sha256"
