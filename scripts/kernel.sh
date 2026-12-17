#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
out="$B/linux32"
config="$MC/sw/mc_defconfig"
img=Image32
cfg=linux32.config
cd "$L"
if ! grep -q 'select HAVE_VIRT_CPU_ACCOUNTING_GEN' arch/riscv/Kconfig; then
    patch -p1 < "$MC/sw/rv32-vtime.patch"
fi
# Prepare the same Kconfig tree before either build. Otherwise the
# 100 Hz .config gains a disabled HZ_25 entry only on the second run.
if ! grep -wq HZ_25 kernel/Kconfig.hz; then
    patch -p1 < "$MC/sw/hz25.patch"
fi
if [ "${TICK_HZ:-100}" = 25 ]; then
    out="$B/linux32-25"
    img=Image32-25
    cfg=linux32-25.config
    sed 's/^CONFIG_HZ_100=y/CONFIG_HZ_25=y/' "$config" >"$B/mc_25_defconfig"
    config="$B/mc_25_defconfig"
fi
mkdir -p "$out"
make O="$out" KCONFIG_ALLCONFIG="$config" allnoconfig
grep -E '^CONFIG_(HZ|ARCH_RV32I|32BIT|MMU|SMP|RISCV_ISA_C|FPU|NR_CPUS|HVC_RISCV_SBI|RISCV_SBI_V01|RISCV_BOOT_SPINWAIT|SERIAL_EARLYCON_RISCV_SBI|BLK_DEV_INITRD|BINFMT_ELF|RISCV_ISA_FALLBACK)=' "$out/.config"
grep -qx "CONFIG_HZ=${TICK_HZ:-100}" "$out/.config"
grep -qx CONFIG_NO_HZ_FULL=y "$out/.config"
grep -qx CONFIG_VIRT_CPU_ACCOUNTING_GEN=y "$out/.config"
make O="$out" -j"$J" Image
cp "$out/arch/riscv/boot/Image" "$MC/images/$img"
cp "$out/.config" "$MC/images/$cfg"
