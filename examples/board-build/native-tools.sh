#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail
export LC_ALL=C
out=$(realpath "${1:?prepared compiler workspace}")
cd "$out"
export PATH="$out/cross/bin:$PATH"
t=riscv32-linux-musl
jobs=${JOBS:-3}
[[ $jobs =~ ^[1-9][0-9]*$ ]]
command -v gperf >/dev/null || { echo "Need gperf on the host PATH" >&2; exit 2; }
build=$(gcc -dumpmachine)
mkdir make-obj "cache-$t"
(
    cd make-obj
    ../make-4.4.1/configure --build="$build" --host="$t" --disable-nls \
        --without-guile --disable-dependency-tracking --disable-load \
        CC="$t-gcc" CFLAGS="-O2 -g0" LDFLAGS=-static
    make -j"$jobs" MAKEINFO=true
    "$t-strip" make
)
(
    cd ccache-3.7.12
    bash autogen.sh
    # The source snapshot needs the two generated tables that release
    # tarballs normally contain. Use the upstream generation rules.
    printf '%s\n' 'extern const char CCACHE_VERSION[];const char CCACHE_VERSION[]="3.7.12";' >src/version.c
    sed -n '/^define generate_gperf_lookup$/,/^$(eval $(call generate_gperf_lookup,envtoconfitems,cat))$/p' \
        dev.mk.in > lookup.mk
    make -f lookup.mk SHELL=/bin/bash '.SHELLFLAGS=-o pipefail -c' GPERF=gperf \
        src/confitems_lookup.c src/envtoconfitems_lookup.c
    for table in src/{confitems,envtoconfitems}_lookup.c; do
        grep -q 'TOTAL_KEYWORDS = [1-9]' "$table" || { echo "Invalid lookup table: $table" >&2; exit 1; }
    done
    touch dev_mode_disabled
)
(
    cd "cache-$t"
    ../ccache-3.7.12/configure --build="$build" --host="$t" --with-bundled-zlib \
        CC="$t-gcc" CFLAGS="-Os -g0" LDFLAGS=-static
    make -j"$jobs" ccache
    "$t-strip" ccache
)
