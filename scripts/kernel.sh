#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
images=${MC_IMAGES:-$MC/images}
mkdir -p "$images"
out="$B/linux32"
config="$MC/sw/mc_defconfig"
if [[ ${MC_PLATFORM:-0} == 1 ]]; then
    # Isolate the additional built-in driver from the original kernel.
    [[ -d $B/linux-platform ]] || cp -a "$L" "$B/linux-platform"
    L=$B/linux-platform
    # Regenerate each modified file from the pinned tree. Do not mistake
    # the presence of a prior revision's symbol for an up-to-date patch.
    apply_platform_patch() {
        local file=$1 patchfile=$2 tmp
        tmp=$(mktemp "$B/.kernel-input.XXXXXX")
        patch -s -o "$tmp" "$S/linux-6.6.76/$file" <"$MC/sw/$patchfile"
        if ! cmp -s "$tmp" "$L/$file"; then install -m 644 "$tmp" "$L/$file"; fi
        rm -- "$tmp"
    }
    apply_platform_patch arch/riscv/kernel/cpufeature.c uniform-harts.patch
    apply_platform_patch kernel/sched/fair.c fair-spread.patch
    apply_platform_patch mm/memory.c tiered-memory.patch
    apply_platform_patch arch/riscv/mm/tlbflush.c sv32-tlb.patch
    cat "$config" "$MC/sw/platform_defconfig" "$MC/sw/rtc_defconfig" >"$B/mc_platform_defconfig"
    config=$B/mc_platform_defconfig
    for file in mc_platform.c mc_platform.h mc_i2c.c; do
        cmp -s "$MC/sw/$file" "$L/drivers/misc/$file" ||
            install -m 644 "$MC/sw/$file" "$L/drivers/misc/$file"
    done
    grep -q 'mc_platform.o' "$L/drivers/misc/Makefile" ||
        echo 'obj-y += mc_platform.o' >>"$L/drivers/misc/Makefile"
    grep -q 'mc_i2c.o' "$L/drivers/misc/Makefile" ||
        echo 'obj-y += mc_i2c.o' >>"$L/drivers/misc/Makefile"
fi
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
cp "$out/arch/riscv/boot/Image" "$images/$img"
cp "$out/.config" "$images/$cfg"
