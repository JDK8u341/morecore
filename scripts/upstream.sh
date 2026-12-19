#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Compile an unpatched kernel. Never use the in-place MoreCore kernel trees.
set -euo pipefail
source "$(dirname "$0")/env.sh"
dest=${MC_IMAGES:?}/upstream
read -r sha archive dir _ < "$MC/scripts/sources.tsv"
[[ $archive == linux-6.6.76.tar.xz && $dir == linux-6.6.76 ]]
printf '%s  %s\n' "$sha" "$S/$archive" | sha256sum -c -
work=$(mktemp -d "$B/upstream.XXXXXXXX")
trap 'if [[ $work == "$B"/upstream.???????? ]]; then rm -rf -- "$work"; fi' EXIT
tar -C "$work" -xf "$S/$archive"
mkdir "$work/obj" "$work/ext"
# Upstream RV32 has tickless idle at 100 Hz. The same Image can boot
# either completely standalone or with a separately built board driver.
sed 's/^CONFIG_NO_HZ_FULL=y$/CONFIG_NO_HZ_IDLE=y/' "$MC/sw/mc_defconfig" > "$work/config"
cat "$MC/sw/rtc_defconfig" >>"$work/config"
printf '%s\n' CONFIG_MODULES=y CONFIG_IP_MULTICAST=y CONFIG_PROC_PAGE_MONITOR=y \
    CONFIG_PROC_SYSCTL=y CONFIG_OVERLAY_FS=y >>"$work/config"
make -C "$work/$dir" O="$work/obj" KCONFIG_ALLCONFIG="$work/config" allnoconfig
make -C "$work/$dir" O="$work/obj" -j"$J" Image modules
cp "$MC/sw/mc_platform."{h,c} "$MC/sw/mc_i2c.c" "$work/ext/"
printf '%s\n' 'obj-m += mc_platform.o mc_i2c.o' >"$work/ext/Makefile"
# The module embeds __FILE__ in diagnostics. Keep temporary build paths
# out of the runtime and the linked ELF build ID.
make -C "$work/$dir" O="$work/obj" M="$work/ext" \
    KCFLAGS="-ffile-prefix-map=$work/ext=sw" -j"$J" modules
mkdir -p "$dest"
install -m 644 "$work/obj/arch/riscv/boot/Image" "$work/ext/"{mc_platform,mc_i2c}.ko "$dest/"
install -m 644 "$work/obj/.config" "$dest/linux-upstream.config"
sha256sum "$dest"/{Image,linux-upstream.config,mc_platform.ko}
