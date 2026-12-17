#!/bin/bash
# Run under WSL 2. MC_BUILD must be on a native Linux filesystem.
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
if [[ -z ${N:-} && -f BUILD.txt ]]; then
    N=$(sed -n 's/^N=\([0-9]*\)$/\1/p' BUILD.txt)
fi
export N=${N:-26} RUNS=${RUNS:-3000000}
[[ $N =~ ^[0-9]+$ && $N -ge 1 && $N -le 32 ]]
for tool in "${CROSS_COMPILE}gcc" riscv64-unknown-elf-gcc qemu-riscv32 dtc cpio python3; do
    command -v "$tool" >/dev/null || { echo "Missing: $tool" >&2; exit 1; }
done
bash scripts/fetch.sh
TICK_HZ=100 bash scripts/kernel.sh
TICK_HZ=25 bash scripts/kernel.sh
bash scripts/musl.sh
bash scripts/busybox.sh
bash scripts/bench.sh
bash scripts/string_test.sh
bash scripts/checks.sh
python3 scripts/images.py "$N"
if [ "${SIM:-1}" = 1 ]; then
    bash scripts/sim.sh
    bash scripts/tlb_test.sh
    iverilog -g2012 -Irtl -s probe_tb -o "$B/probe_tb" rtl/{core,alu,mul,valid}.sv sim/probe_tb.sv
    vvp "$B/probe_tb"
    if [[ -f rtl/alu.sv ]]; then bash scripts/logic_test.sh; fi
    if [[ -f rtl/valid.sv ]]; then
        iverilog -g2012 -s valid_tb -o "$B/valid" rtl/valid.sv sim/valid_tb.sv
        vvp "$B/valid"
    fi
    if [[ -f rtl/count.sv ]]; then
        iverilog -g2012 -s highcount_tb -o "$B/highcount" rtl/count.sv sim/highcount_tb.sv
        vvp "$B/highcount"
    fi
    if [[ -f sim/div_tb.sv ]]; then bash scripts/div_test.sh; fi
    if [[ -f sim/priv_tb.sv ]]; then
        iverilog -g2012 -s priv_tb -o "$B/priv_tb" rtl/priv.sv sim/priv_tb.sv
        vvp "$B/priv_tb"
    fi
    iverilog -g2012 -s l2_tb -o "$B/l2bench" rtl/l2.sv sim/l2_tb.sv
    vvp "$B/l2bench"
    bash scripts/bridge_test.sh
    bash scripts/fptest.sh "${FP_ROUNDS:-10000}"
fi
bash scripts/smoke.sh
if [ "${SIM:-1}" = 1 ]; then bash scripts/alias.sh "$N"; else bash scripts/alias.sh; fi
(if [ "${SIM:-1}" != 1 ]; then unset N; fi
 bash scripts/isa.sh)
bash scripts/mcheck.sh
bash scripts/shiftcheck.sh
bash scripts/pipecheck.sh
bash scripts/recall.sh
bash scripts/probes.sh
bash scripts/returns.sh
SIM=0 MUL_LOOPS=2048000 bash scripts/mulrate.sh
SIM=0 FD_LOOPS=4096 bash scripts/fdrate.sh
SIM=0 FP_BOARD_ROUNDS=2000 bash scripts/fpboard.sh
if [ "${SIM:-1}" = 1 ]; then
    CYCLES=160000000 "$B/bin/sim$N" "0x80000000:$MC/images/mcheck-$N.bin"
fi
sha256sum images/{Image32,Image32-25,initramfs.cpio.gz,mc$N.dtb,mc$N-100.dtb,smoke$N.bin,isa.bin,mcheck.bin,mcheck-$N.bin,shifts-$N.bin,pipe-$N.bin,recall-$N.bin,probes-$N-same.bin,probes-$N-spread.bin,returns-$N.bin,mulrate-$N-2048000.bin,fdrate-$N-4096.bin,fpboard-$N-2000.bin,alias.bin,dhry-$N-$RUNS.bin}
