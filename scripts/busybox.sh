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
# Recreate the one edited applet from the pinned input so a switch between
# standalone and platform builds cannot keep a stale, patched object.
df_src=$(mktemp "$B/.df.XXXXXXXX")
trap 'rm -f -- "$df_src"' EXIT
tar -xOf "$S/busybox-1.36.1.tar.bz2" busybox-1.36.1/coreutils/df.c >"$df_src"
if [[ ${MC_PLATFORM:-0} == 1 ]]; then
    patch -s -f "$df_src" <"$MC/sw/busybox-df.patch"
fi
cmp -s "$df_src" coreutils/df.c || install -m 644 "$df_src" coreutils/df.c
args=(ARCH=riscv CROSS_COMPILE="$CROSS_COMPILE" CC="$B/bin/mc-gcc" EXTRA_CFLAGS="-O2 -fno-strict-aliasing")
if [ ! -e .config ]; then
 make "${args[@]}" defconfig
 sed -i -E 's/# CONFIG_STATIC is not set/CONFIG_STATIC=y/; s/^CONFIG_(TC|HWCLOCK|NANDWRITE|NANDDUMP|I2CDETECT|I2CDUMP|I2CGET|I2CSET|I2CTRANSFER|UBIATTACH|UBIDETACH|UBIMKVOL|UBIRMVOL|UBIRSVOL|UBIUPDATEVOL|FLASHCP|FLASH_ERASEALL|FLASH_LOCK|FLASH_UNLOCK|MODPROBE|DEPMOD|INSMOD|RMMOD|MODINFO|LSMOD|SHA3SUM|SHA512SUM)=y/# CONFIG_\1 is not set/' .config
fi
# Standalone boots run on a writable initramfs. BusyBox's default hides
# rootfs from both the mount list and the path lookup used by "df /".
# Apply this to incremental builds as well as freshly extracted sources.
sed -i 's/^CONFIG_FEATURE_SKIP_ROOTFS=y$/# CONFIG_FEATURE_SKIP_ROOTFS is not set/' .config
if [[ ${MC_PLATFORM:-0} == 1 ]]; then
    sed -i -E 's/^# CONFIG_(INSMOD|LSMOD) is not set$/CONFIG_\1=y/' .config
    # Re-enabling insmod after an older build does not restore the
    # modutils defaults. Keep fresh and incremental builds identical.
    sed -i -E 's/^CONFIG_(FEATURE_CMDLINE_MODULE_OPTIONS|FEATURE_MODPROBE_SMALL_CHECK_ALREADY_LOADED)=y$/# CONFIG_\1 is not set/' .config
fi
make "${args[@]}" oldconfig </dev/null
grep -qx '# CONFIG_FEATURE_SKIP_ROOTFS is not set' .config
make "${args[@]}" -j"$J" busybox
images=${MC_IMAGES:-$MC/images}
mkdir -p "$images"
cp .config "$images/busybox.config"
cp busybox "$images/busybox"
qemu-riscv32 busybox sh -c 'echo BusyBox-RV32-OK'
