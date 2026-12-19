#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
kit=$(CDPATH= cd -- "${1:?kit}" && pwd)
mkdir -m 700 "${2:?fresh test directory}"
cd "$2"
export LC_ALL=C PATH="$kit/bin:/bin:/sbin:/usr/bin" TMPDIR="$PWD"
unset GCC_EXEC_PREFIX COMPILER_PATH CPATH LIBRARY_PATH
test "$(gcc -dumpmachine)" = riscv32-linux-musl
src=$kit/tune.c
gcc -O2 -DMC_CALLER -c "$src" -o default.o
gcc -O2 -DMC_CALLER -mtune=rocket -c "$src" -o caller.o
cmp default.o caller.o
check() {
    compiler=$1
    shift
    "$compiler" -O2 -Wall -Wextra -Werror "$@" -c "$src" -o kernel.o
    readelf -h kernel.o | grep '0x4, double-float ABI'
    objdump -d kernel.o >kernel.dis
    grep -Eq '[[:space:]]divu[[:space:]]' kernel.dis
    grep -Eq '[[:space:]]div[[:space:]]' kernel.dis
    if grep -Eq '[[:space:]]remu?[[:space:]]' kernel.dis; then exit 1; fi
    sed -n '/<twice>:/,/^$/p' kernel.dis | grep -Eq '[[:space:]]add[[:space:]]'
    gcc -static -pthread kernel.o caller.o -o probe
    ./probe
}
check gcc -march=rv32imafd_zicsr_zifencei -mabi=ilp32d -mtune=morecore
if test -x "$kit/bin/g++"; then check g++ -mcpu=morecore; fi
echo 'MoreCore GCC PASS'
