#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Collect corresponding sources for the offline native developer package.
set -euo pipefail
export LC_ALL=C
here=$(cd "$(dirname "$0")" && pwd)
root=$(realpath "$here/../..")
lab=$(realpath "${1:?prepared compiler workspace}")
out=$(realpath -m "${2:?output directory}")
name=src-morecore-native-14.3.0
profile=${3:-stock}
[[ $profile == stock || $profile == pgo || $profile == tune ]]
if [[ $profile != stock ]]; then name+=-$profile; fi
base=$lab/musl-cross-make-master
mkdir -p "$out"
test ! -e "$out/$name.tar.gz"
work=$(mktemp -d "$out/.pl-src.XXXXXXXX")
trap 'if [[ $work == "$out"/.pl-src.???????? ]]; then rm -rf -- "$work"; fi' EXIT
dst=$work/$name
mkdir -p "$dst/inputs" "$dst/examples/board-build"
while read -r hash file; do
    case "$file" in
        linux-6.6.76.tar.xz) src=${MC_LINUX_ARCHIVE:-$lab/$file} ;;
        make-*|ccache-*|lua-*|mcm-*) src=$lab/$file ;;
        *) src=$base/sources/$file ;;
    esac
    if [[ -n ${MC_SOURCE_INPUTS:-} ]]; then src=$MC_SOURCE_INPUTS/$file; fi
    cp -L "$src" "$dst/inputs/$file"
done <"$here/inputs.sha256"
(cd "$dst/inputs"; sha256sum --strict -c "$here/inputs.sha256")
cp "$root/LICENSE" "$dst/"
cp "$here/"{native-*.sh,native-qemu.py,inputs.sha256,native.mak,wall.c,mc-make,stage.sh,finish-kit.sh,pl-lua.sh,lua-build.sh,pl-series.sh,profile-pl.sh,smoke-kit.sh,README.md} "$dst/examples/board-build/"
mkdir -p "$dst/scripts"
install -m755 "$root/scripts/pl_build_results.py" "$dst/scripts/"
if [[ $profile == pgo ]]; then
    test -f "$lab/profiles-pl/complete"
    test -s "$lab/profiles-pl/tree-ssa.gcda"
    mkdir "$dst/profiles-pl"
    install -m644 "$lab/profiles-pl"/*.gcda "$dst/profiles-pl/"
    (cd "$dst/profiles-pl"; sha256sum -- *.gcda > SHA256SUMS)
    training=${MC_TRAINING_ROOT:-$root}
    mkdir "$dst/sw"
    for src in sw/{mcfetch,mcmem,mcbuf,mcworker,mcio,mcname,mc_matmul,ptecheck,vmcheck}.c \
               sw/{mc_logo,mc_panel,mc_platform}.h; do
        install -m644 "$training/$src" "$dst/$src"
    done
elif [[ $profile == tune ]]; then
    install -m644 "$here"/{gcc-14.3.0-morecore.patch,tune.c} "$dst/examples/board-build/"
    install -m755 "$here/smoke-tune.sh" "$dst/examples/board-build/"
    mkdir "$dst/sim"
    install -m644 "$root/sim/tune.S" "$dst/sim/"
fi
cp "$here/README.md" "$dst/"
(
    cd "$dst"
    chmod 755 examples/board-build/{*.sh,mc-make,native-qemu.py}
    chmod 644 inputs/* examples/board-build/{*.mak,*.md,*.sha256,*.c} LICENSE README.md
    chmod 755 inputs/config.sub
    find . -type f ! -path ./SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS
)
cd "$out"
tar --sort=name --format=gnu --owner=0 --group=0 --numeric-owner --mtime=@1797379200 -C "$work" -cf - "$name" \
    | gzip -n -1 > "$work/$name.tar.gz"
gzip -t "$work/$name.tar.gz"
mv -- "$work/$name.tar.gz" .
sha256sum "$name.tar.gz" | tee "$name.tar.gz.sha256"
