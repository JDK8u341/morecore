#!/bin/bash
# Isolated software build. Set CORE_HZ from the routed implementation.
set -euo pipefail
export MC_BUILD=${MC_BUILD:-$HOME/mc-platform}
export MC_ABI=ilp32d MC_PLATFORM=1 N=${N:-26} RUNS=3000000
source "$(dirname "$0")/env.sh"
cd "$MC"
export MC_IMAGES=${MC_IMAGES:-$MC/build/platform/images}
mkdir -p "$MC_IMAGES"
python3 -B scripts/platform_inventory.py begin
if [[ ${1:-} != incremental ]]; then
    bash scripts/fetch.sh
    bash scripts/musl.sh
fi
bash scripts/busybox.sh
bash scripts/dropbear.sh
mkdir -p "$MC_IMAGES/licenses"
cp "$B/busybox-$MC_ABI/LICENSE" "$MC_IMAGES/licenses/BusyBox"
cp "$S/musl-1.2.5/COPYRIGHT" "$MC_IMAGES/licenses/musl"
cp "$S/linux-6.6.76/COPYING" "$MC_IMAGES/licenses/Linux"
cp "$S/linux-6.6.76/LICENSES/exceptions/Linux-syscall-note" "$MC_IMAGES/licenses/"
cp "$MC/sw/dhry/BSD-2-Clause" "$MC_IMAGES/licenses/Dhrystone"
TICK_HZ=25 bash scripts/kernel.sh
TICK_HZ=100 bash scripts/kernel.sh
bash scripts/upstream.sh
bash scripts/bench.sh
python3 -B scripts/brand.py
bash scripts/gemm_thread.sh "$B/mcgemm-thread.o"
for name in mcbuf mcworker mcname mcfetch mcclock mcgemm mcmem mcio rv32m; do
    sources=("sw/$name.c")
    if [[ $name == mcworker ]]; then
        worker=${MC_KERNEL:-sw/mc_matmul.c}
        sources+=("$worker")
    elif [[ $name == mcgemm ]]; then
        sources+=(sw/mc_gemm.c "$B/mcgemm-thread.o")
    fi
    "$B/bin/mc-gcc" -O3 -pthread -Wall -Wextra -Werror -Isw "${sources[@]}" -o "$B/$name"
    ${CROSS_COMPILE}strip -o "$MC_IMAGES/$name" "$B/$name"
done
realpath --relative-to="$MC" "$worker" >"$MC_IMAGES/worker-kernel"
bash scripts/checks.sh
bash scripts/hp0_test.sh
cp "$B/hp0.bin" "$MC_IMAGES/"
gcc -std=gnu11 -Wall -Wextra -Werror -O2 -Isw -pthread sim/platform_host.c -o "$B/hosttest"
"$B/hosttest"
gcc -std=gnu11 -Wall -Wextra -Werror -O2 sim/console_host.c -o "$B/console-host"
"$B/console-host"
gcc -std=gnu11 -Wall -Wextra -Werror -O2 -Isw sim/clock_host.c -o "$B/clock-host"
"$B/clock-host"
gcc -std=gnu11 -Wall -Wextra -Werror -O3 -pthread -Isw sw/mcgemm.c sw/mc_gemm.c -o "$B/gemm-host"
"$B/gemm-host" test
qemu-riscv32 "$MC_IMAGES/mcgemm" test
if [[ $worker == sw/mc_matmul.c ]]; then
    gcc -std=gnu11 -Wall -Wextra -Werror -O3 -pthread -Isw sim/matrix_host.c "$worker" -o "$B/matrix-host"
    "$B/matrix-host"
fi
grep -Fx 'CONFIG_INSMOD=y' "$MC_IMAGES/busybox.config"
grep -Fx '# CONFIG_FEATURE_SKIP_ROOTFS is not set' "$MC_IMAGES/busybox.config"
python3 -B scripts/platform_inventory.py finish
sha256sum "$MC_IMAGES"/{Image32-25,Image32,initramfs.cpio.gz,mc$N.dtb,hp0.bin}
