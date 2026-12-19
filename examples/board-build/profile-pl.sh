#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build the RV32 compiler itself on the workstation. Train the generated
# native cc1 on project sources in user-mode QEMU. No Lua input is used
# for training. A PL build only needs the final RV32, statically linked kit.
set -euo pipefail
export LC_ALL=C
lab=$(realpath "${1:?native toolchain workspace}")
mode=${2:?train or use}
mc=$(realpath "${3:?MoreCore repository}")
t=riscv32-linux-musl
v=14.3.0
base=$lab/musl-cross-make-master
export PATH="$lab/cross/bin:/usr/local/bin:/usr/bin:/bin"
unset ARCH CROSS_COMPILE CFLAGS CXXFLAGS LDFLAGS
profiles=$lab/profiles-pl
out=$lab/pl-$mode
bindir=$lab/pl-wrap-$mode
jobs=${JOBS:-3}
case "$mode" in
    train)
        flags="-fprofile-generate=$profiles"
        if [[ -e "$profiles/complete" ]]; then echo "Already trained" >&2; exit 2; fi
        ;;
    use)
        flags="-fprofile-use=$profiles -fprofile-correction -Wno-missing-profile"
        test -f "$profiles/complete"
        test -s "$profiles/tree-ssa.gcda"
        ;;
    *) exit 2 ;;
esac
mkdir -p "$bindir" "$profiles" "$out"
# Keep header names stable across build roots. GCC hashes source names for
# internal functions when matching profiles, including C++ system headers.
# The driver and the preprocessor independently canonicalize paths. Keeping
# only the driver relative still changes ipa-cp.o and tree-diagnostic-path.o
# when the bootstrap compiler is installed in a different directory.
# Only the native compiler is instrumented, not build tools like genattrtab.
for cmd in gcc g++ cc c++; do
    tool=$cmd
    [[ $cmd == cc ]] && tool=gcc
    [[ $cmd == c++ ]] && tool=g++
    compiler=$(command -v "$t-$tool")
    cat > "$bindir/$t-$cmd" <<WRAP
#!/bin/bash
set -eu
extra=()
if [[ \$PWD == */obj_gcc/gcc ]]; then
    extra=($flags -fprofile-prefix-path="\$PWD" -no-canonical-prefixes -fno-canonical-system-headers)
    args=()
    for arg in "\$@"; do
        case "\$arg" in
            -I"$lab"/*) arg="-I../../../../../../\${arg#-I"$lab"/}" ;;
        esac
        args+=("\$arg")
    done
    exec "../../../../../../cross/bin/$t-$tool" "\${args[@]}" "\${extra[@]}"
fi
exec "$compiler" "\$@" "\${extra[@]}"
WRAP
    chmod +x "$bindir/$t-$cmd"
done
export PATH="$bindir:$PATH" MAKEINFO=true
cd "$base"
dir=build/pl-$mode/$t
make NATIVE=1 HOST="$t" BUILD_DIR="$dir" "$dir/config.mak" "$dir/Makefile" >/dev/null
cd "$dir"
conf='--disable-nls --disable-shared --disable-werror --disable-analyzer CFLAGS="-O2 -g0 -ffunction-sections -fdata-sections" CXXFLAGS="-O2 -g0 -ffunction-sections -fdata-sections" LDFLAGS="-static -s -Wl,--gc-sections"'
make -j"$jobs" NATIVE=1 HOST="$t" SYSROOT=/ COMMON_CONFIG="$conf" \
    TOOLCHAIN_CONFIG="--enable-languages=c" OUTPUT="$out" obj_gcc/gcc/.lc_built
make -C obj_gcc -j"$jobs" DESTDIR="$out" MULTILIB_OSDIRNAMES= INFO_DEPS= infodir= \
    ac_cv_prog_lex_root=lex.yy MAKEINFO=false install-gcc
front="$out/libexec/gcc/$t/$v/cc1"
file "$front"
readelf -h "$front" | grep '0x4, double-float ABI'
if [[ $mode == train ]]; then
    printf '#!/bin/sh\nexec qemu-riscv32 "%s" "$@"\n' "$front" > "$bindir/cc1"
    chmod +x "$bindir/cc1"
    cd "$mc"
    for src in sw/{mcfetch,mcmem,mcbuf,mcworker,mcio,mcname,mc_matmul,ptecheck,vmcheck}.c; do
        echo "Train $src"
        "$lab/cross/bin/$t-gcc" -B"$bindir/" -Isw -O2 -Wall -std=gnu11 -c "$src" -o "$out/train.o"
    done
    test -s "$profiles/tree-ssa.gcda"
    find "$profiles" -name '*.gcda' | wc -l
    du -sh "$profiles"
    touch "$profiles/complete"
fi
