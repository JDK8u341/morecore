#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Finish a fresh devkit without touching system tools or the user's shell.
set -euo pipefail
export LC_ALL=C
from=$(cd "$(dirname "$0")" && pwd)
tool=$(realpath "${1:?kit}")
cache=$(realpath "${2:?ccache binary}")
cd "$tool"
test -x bin/make
prefix=
if [[ -x bin/riscv32-linux-musl-gcc ]]; then
    prefix=riscv32-linux-musl-
    install -m755 "$from/comparison/mc-put" bin/
    install -m644 "$from/comparison/mcstage.py" bin/
    for cmd in gcc cc g++ c++ ar ranlib as ld nm objcopy objdump strip readelf size; do
        if test -x "bin/$prefix$cmd"; then ln -s "$prefix$cmd" "bin/$cmd"; fi
    done
fi
install -m755 "$cache" bin/ccache
install -m755 "$from/mc-make" bin/
mkdir cache-bin
for compiler in gcc cc g++ c++;do
    if [[ -x bin/$compiler ]];then
        ln -s ../bin/ccache "cache-bin/$compiler"
        if [[ -n $prefix ]]; then ln -s ../bin/ccache "cache-bin/$prefix$compiler";fi
    fi
done

find . -type f ! -name 'toolchain.id' -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1 > toolchain.id
