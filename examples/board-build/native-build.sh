#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Offline workstation bootstrap. All programs staged for the board are RV32.
set -euo pipefail
export LC_ALL=C TZ=UTC
export TAR_OPTIONS=--no-same-owner
here=$(cd "$(dirname "$0")" && pwd)
src=$(realpath "${1:?pinned input directory}")
out=$(realpath -m "${2:?fresh Linux working directory}")
jobs=${JOBS:-3}
profile=${3:-stock}
[[ $profile == stock || $profile == pgo || $profile == tune ]]
[[ $jobs =~ ^[1-9][0-9]*$ && $out != *" "* && $src != *" "* ]]
# Fail before bootstrapping GCC if the host cannot generate ccache's tables.
for tool in gcc g++ make autoconf gperf perl gawk bison flex rsync tar gzip xz; do
    command -v "$tool" >/dev/null || { echo "Missing host tool: $tool" >&2; exit 2; }
done
(cd "$src"; sha256sum --strict -c "$here/inputs.sha256")
mkdir -p "$(dirname "$out")"
mkdir "$out"
cd "$out"
unset ARCH CROSS_COMPILE CFLAGS CXXFLAGS LDFLAGS CC CXX HOST NATIVE MAKEFLAGS MFLAGS
export MC_LINUX_SOURCE="$out/linux-6.6.76" MAKEINFO=true
export SOURCE_DATE_EPOCH=1797379200
t=riscv32-linux-musl
for f in linux-6.6.76.tar.xz make-4.4.1.tar.gz ccache-3.7.12.tar.gz lua-5.4.8.tar.gz; do
    tar -xf "$src/$f"
done
base=$out/musl-cross-make-master
mkdir "$base"
tar --strip-components=1 -C "$base" -xf "$src/mcm-33ed1915d66485ac9a5efd5995410bca6cd8ff26.tar.gz"
cp "$here/native.mak" "$base/config.mak"
# Passing SOURCES forbids musl-cross-make from downloading missing archives.
make -C "$base" SOURCES="$src" -j"$jobs" OUTPUT="$out/cross" install
export PATH="$out/cross/bin:$PATH"
make -C "$base" NATIVE=1 SOURCES="$src" -j"$jobs" OUTPUT="$out/native" install
bash "$here/native-tools.sh" "$out"
if [[ $profile == pgo ]]; then
    snapshot=$here/../../profiles-pl
    if [[ -d $snapshot && ${MC_RETRAIN:-0} != 1 ]]; then
        # Training runs can vary with allocator layout and process timing.
        # Use the release inputs for a bit-for-bit build by default.
        (cd "$snapshot"; sha256sum --strict --quiet -c SHA256SUMS)
        mkdir "$out/profiles-pl"
        cp "$snapshot"/*.gcda "$out/profiles-pl/"
        touch "$out/profiles-pl/complete"
    else
        bash "$here/profile-pl.sh" "$out" train "$here/../.."
    fi
    bash "$here/profile-pl.sh" "$out" use "$here/../.."
elif [[ $profile == tune ]]; then
    bash "$here/native-tune.sh" "$out"
fi
bash "$here/native-pack.sh" "$out" "$out/releases" cxx "$profile"
