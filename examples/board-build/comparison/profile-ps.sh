#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Train the ARM-hosted GCC on MoreCore applications using QEMU user mode.
# No target compiler option is changed by profile generation.
set -euo pipefail
lab=$(realpath "${1:?toolchain directory}")
mode=${2:?train or use}
mc=$(realpath "${3:?MoreCore source directory}")
cd "$lab"
host=arm-linux-gnueabihf
t=riscv32-linux-musl
export PATH="$lab/cross/bin:/usr/local/bin:/usr/bin:/bin"
if [[ -f "$lab/armtools/usr/bin/$host-gcc" ]]; then
    export PATH="$lab/armtools/usr/bin:$PATH"
    export LD_LIBRARY_PATH="$lab/armtools/usr/lib/x86_64-linux-gnu"
fi
unset ARCH CROSS_COMPILE CFLAGS CXXFLAGS LDFLAGS
profiles=$lab/profiles-ps
out=$lab/ps-$mode
bindir="$lab/pgo-$mode"
mkdir -p "$bindir" "$profiles" "$out"
case "$mode" in
  train) flags="-fprofile-generate=$profiles" ;;
  use) flags="-fprofile-use=$profiles -fprofile-correction -fprofile-partial-training -Wno-error=coverage-mismatch"
       test -s "$profiles/tree-ssa.gcda" ;;
  *) exit 2 ;;
esac
for cmd in gcc g++ cc c++;do
    tool=$cmd
    [[ $cmd == cc ]] && tool=gcc
    [[ $cmd == c++ ]] && tool=g++
    compiler=$(command -v "$host-$tool")
    sys=()
    if [[ -d "$lab/armtools" ]];then sys=("--sysroot=$lab/armtools");fi
    cat > "$bindir/$host-$cmd" <<WRAP
#!/bin/bash
set -eu
extra=()
if [[ \$PWD == */obj_gcc/gcc ]];then
    extra=($flags -fprofile-prefix-path="\$PWD")
fi
exec "$compiler" ${sys[*]} -mcpu=cortex-a9 -mfpu=neon -mfloat-abi=hard "\$@" "\${extra[@]}"
WRAP
    chmod +x "$bindir/$host-$cmd"
done
export PATH="$bindir:$PATH"
export MAKEINFO=true
base="$lab/musl-cross-make-master"
cd "$base"
dir=build/arm-$mode/$t
make HOST="$host" BUILD_DIR="$dir" "$dir/config.mak" "$dir/Makefile" >/dev/null
cd "$dir"
mkdir -p "$lab/header-root/usr"
if [[ ! -e "$lab/header-root/usr/include" ]]; then
    ln -s "$lab/cross/$t/include" "$lab/header-root/usr/include"
fi
conf='--disable-nls --disable-shared --disable-werror --disable-analyzer CFLAGS="-O2 -g0" CXXFLAGS="-O2 -g0" LDFLAGS="-static -s -fuse-ld=gold"'
make -j"${JOBS:-5}" HOST="$host" SYSROOT="/$t" COMMON_CONFIG="$conf" \
    TOOLCHAIN_CONFIG="--with-build-sysroot=$lab/header-root --enable-languages=c" OUTPUT="$out" obj_gcc/gcc/.lc_built
make -C obj_gcc -j"${JOBS:-5}" DESTDIR="$out" MULTILIB_OSDIRNAMES= INFO_DEPS= infodir= ac_cv_prog_lex_root=lex.yy MAKEINFO=false install-gcc
front="$out/libexec/gcc/$t/14.3.0/cc1"
file "$front"
if [[ $mode == train ]]; then
    printf '#!/bin/sh\nexec qemu-arm -cpu cortex-a9 "%s" "$@"\n' "$front" > "$bindir/cc1"
    chmod +x "$bindir/cc1"
    cd "$mc"
    for src in sw/{mcfetch,mcmem,mcbuf,mcworker,mcio,mcname,mc_matmul}.c board/platform/{libmorecore,mcservice}.c; do
        echo "Train $src"
        "$t-gcc" -B"$bindir/" -Isw -O2 -Wall -std=gnu11 -c "$src" -o "$out/temp.o"
    done
    find "$profiles" -name '*.gcda' | wc -l
    du -sh "$profiles"
fi
