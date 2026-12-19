#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Create a relocatable native C/C++ toolchain. Never package the bootstrap
# compiler, a workstation object, a deployment client or a host service.
set -euo pipefail
export LC_ALL=C
here=$(cd "$(dirname "$0")" && pwd)
lab=$(realpath "${1:?prepared compiler workspace}")
out=$(realpath -m "${2:?fresh output directory}")
lang=${3:-cxx}
profile=${4:-stock}
[[ $lang == c || $lang == cxx ]]
[[ $profile == stock || $profile == pgo || $profile == tune ]]
t=riscv32-linux-musl
v=14.3.0
name=morecore-native-$lang-$v
if [[ $profile != stock ]]; then name+=-$profile; fi
base=$lab/musl-cross-make-master
# A partial bootstrap tree can contain LICENSE yet omit the project
# copyright notes. A full offline rebuild includes both files.
test -s "$base/LICENSE" && test -s "$base/COPYRIGHT" || {
    echo "Missing musl-cross-make LICENSE or COPYRIGHT" >&2; exit 1;
}
kit=$out/$name
mkdir "$out"
unset MC_NATIVE MC_ARM
bash "$here/stage.sh" "$lab" pl "$kit" "$lang"
if [[ $profile == pgo ]]; then
    # Replace only the native C front end in the new kit. Compute the cache
    # namespace afterwards so neither variant can reuse the other's objects.
    front=libexec/gcc/$t/$v/cc1
    test -f "$lab/profiles-pl/complete" && test -s "$lab/profiles-pl/tree-ssa.gcda" || exit 1
    test -x "$lab/pl-use/$front"
    install -m755 "$lab/pl-use/$front" "$kit/$front"
    printf '%s\n' 'PGO C compiler. GCC -fanalyzer is unavailable. Use the stock package for static analysis.' >"$kit/PROFILE"
elif [[ $profile == tune ]]; then
    # Driver, C and C++ must all recognize -mcpu and -mtune, even for
    # preprocessing. Binutils and the ABI-compatible sysroot are unchanged.
    patch_sha=$(sha256sum "$here/gcc-$v-morecore.patch" | cut -d' ' -f1)
    test "$(cat "$lab/pl-tune/.morecore-sha256")" = "$patch_sha"
    for f in bin/gcc libexec/gcc/$t/$v/{cc1,collect2}; do
        install -m755 "$lab/pl-tune/$f" "$kit/$f"
    done
    if [[ $lang == cxx ]]; then
        for f in bin/g++ libexec/gcc/$t/$v/cc1plus; do
            install -m755 "$lab/pl-tune/$f" "$kit/$f"
        done
    fi
    printf '%s\n' "MoreCore GCC patch $patch_sha" 'Default tune rocket. Opt in with -mtune=morecore or -mcpu=morecore.' >"$kit/PROFILE"
    install -m755 "$here/smoke-tune.sh" "$kit/bin/mc-tune-test"
    install -m644 "$here/tune.c" "$kit/"
fi
bash "$here/finish-kit.sh" "$kit" "$lab/cache-$t/ccache"
"$lab/cross/bin/$t-gcc" -std=c11 -O2 -Wall -Wextra -Werror -s -static "$here/wall.c" -o "$kit/bin/wall"
install -m755 "$here/smoke-kit.sh" "$kit/bin/mc-smoke"
install -m755 "$here/"{pl-lua.sh,lua-build.sh,pl-series.sh} "$kit/bin/"
install -m644 "$here/inputs.sha256" "$here/README.md" "$kit/"
for item in "$base" "$base/"{binutils-2.44,gcc-$v,gmp-6.3.0,mpc-1.3.1,mpfr-4.2.2,musl-1.2.5} \
            "$lab/make-4.4.1" "$lab/ccache-3.7.12"; do
    mkdir -p "$kit/LICENSES/${item##*/}"
    for license in "$item"/{COPY*,GPL-3.0.txt,LICENSE,LICENSE.adoc}; do
        if test -f "$license"; then install -m644 "$license" "$kit/LICENSES/${item##*/}/"; fi
    done
    test -n "$(ls -A "$kit/LICENSES/${item##*/}")"
done
linux=${MC_LINUX_SOURCE:-$lab/linux-6.6.76}
mkdir "$kit/LICENSES/linux"
install -m644 "$linux"/{COPYING,LICENSES/exceptions/Linux-syscall-note,LICENSES/preferred/GPL-2.0} "$kit/LICENSES/linux/"
install -m644 "$here/../../LICENSE" "$kit/LICENSES/morecore"
# Static PL programs and a small set of explicit /bin/sh scripts only.
cd "$kit"
for exe in bin/* libexec/gcc/$t/$v/*; do
    case "$exe" in
        bin/mc-smoke|bin/mc-tune-test|bin/mc-make|bin/lua-build.sh|bin/pl-lua.sh|bin/pl-series.sh)
            grep -Fxq '#!/bin/sh' "$exe"
            continue ;;
    esac
    header=$(readelf -h "$exe")
    grep -q 'Class:.*ELF32' <<<"$header"
    grep -q 'Machine:.*RISC-V' <<<"$header"
    grep -q 'Flags:.*0x4, double-float ABI' <<<"$header"
    phdr=$(readelf -l "$exe")
    if grep -Eq 'INTERP|DYNAMIC' <<<"$phdr"; then echo "Dynamic ELF: $exe" >&2; exit 1; fi
done
# No symlink in the compressed toolchain should resolve outside the kit.
while IFS= read -r -d '' link; do
    dest=$(realpath -e "$link")
    [[ $(readlink "$link") != /* && $dest == "$kit/"* ]]
done < <(find . -type l -print0)
find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS
sha256sum --quiet -c SHA256SUMS
cd "$out"
tar --sort=name --format=gnu --owner=0 --group=0 --numeric-owner --mtime=@1797379200 -cf - "$name" \
    | gzip -n -6 > "$name.tar.gz"
sha256sum "$name.tar.gz" | tee "$name.tar.gz.sha256"
du -sh "$kit" "$name.tar.gz"
