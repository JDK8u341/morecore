#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
rt=$(riscv64-unknown-elf-gcc -march="$LIBARCH" -mabi="$MC_ABI" -print-libgcc-file-name)
test -s "$rt"
mkdir -p "$B/musl$SUFFIX"
cd "$B/musl$SUFFIX"
sys="$B/sysroot$SUFFIX"
"$S/musl-1.2.5/configure" --target=riscv32-linux-musl --disable-shared --prefix="$sys" --enable-wrapper=gcc CC=${CROSS_COMPILE}gcc CROSS_COMPILE=$CROSS_COMPILE CFLAGS="-march=$MARCH -mabi=$MC_ABI -mstrict-align -O2 -fno-pie" LIBCC="$rt"
make -j"$J" && make install
make -C "$L" O="$B/headers" -j"$J" headers_install INSTALL_HDR_PATH="$sys"
cp "$rt" "$sys/lib/libgcc.a"
cp "$MC/scripts/mc-gcc" "$B/bin/mc-gcc"
chmod +x "$B/bin/mc-gcc"
printf '#include <stdio.h>\nint main(){puts("musl RV32 OK");}\n' > test.c
"$B/bin/mc-gcc" test.c -o test
qemu-riscv32 ./test
