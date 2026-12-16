#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
cp "$MC/scripts/mc-gcc" "$B/bin/mc-gcc"
chmod +x "$B/bin/mc-gcc"
cd "$B/musl$SUFFIX"
"$B/bin/mc-gcc" test.c -o test
qemu-riscv32 ./test
bb="$B/busybox-$MC_ABI"
if [ ! -f "$bb/Makefile" ]; then
    mkdir -p "$bb"
    tar -xf "$S/busybox-1.36.1.tar.bz2" --strip-components=1 -C "$bb"
fi
cd "$bb"
args=(ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" CC="$B/bin/mc-gcc" EXTRA_CFLAGS="-O2 -fno-strict-aliasing")
if [ ! -e .config ]; then
 make "${args[@]}" defconfig
 sed -i -E 's/# CONFIG_STATIC is not set/CONFIG_STATIC=y/; s/^CONFIG_(TC|HWCLOCK|NANDWRITE|NANDDUMP|I2CDETECT|I2CDUMP|I2CGET|I2CSET|I2CTRANSFER|UBIATTACH|UBIDETACH|UBIMKVOL|UBIRMVOL|UBIRSVOL|UBIUPDATEVOL|FLASHCP|FLASH_ERASEALL|FLASH_LOCK|FLASH_UNLOCK|MODPROBE|DEPMOD|INSMOD|RMMOD|MODINFO|LSMOD|SHA3SUM|SHA512SUM)=y/# CONFIG_\1 is not set/' .config
 make "${args[@]}" oldconfig </dev/null
fi
make "${args[@]}" -j"$J" busybox
cp .config "$MC/images/busybox.config"
cp busybox "$MC/images/busybox"
qemu-riscv32 busybox sh -c 'echo BusyBox-RV32-OK'
