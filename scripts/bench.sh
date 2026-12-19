#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
images=${MC_IMAGES:-$MC/images}
mkdir -p "$images"
N=${N:-26}
RUNS=${RUNS:-2000000}
mkdir -p "$B/bench"
cd "$B/bench"
src="$MC/sw/dhry"
opts=(-O3 -fno-inline -fno-lto -fno-ipa-cp -fno-ipa-icf -fno-ipa-sra -mrelax -fno-builtin-strcmp)
bare=(-ffreestanding -fno-pic -mcmodel=medany -msmall-data-limit=0 -march=rv32ima_zicsr_zifencei -mabi=ilp32 -mstrict-align)
for file in dhry_1.c dhry_2.c port.c strings.S; do
    "$B/bin/mc-gcc" "${opts[@]}" -c "$src/$file" -o "linux-$file.o"
    ${CROSS_COMPILE}gcc "${opts[@]}" "${bare[@]}" -fbuiltin -c "$src/$file" -o "bare-$file.o"
done
"$B/bin/mc-gcc" "${opts[@]}" -c "$src/linux.c" -o linux.o
"$B/bin/mc-gcc" -Wl,--relax linux-dhry_1.c.o linux-dhry_2.c.o linux-strings.S.o linux-port.c.o linux.o -o dhrystone
${CROSS_COMPILE}strip -o "$images/dhrystone" dhrystone
${CROSS_COMPILE}objdump -d dhrystone >linux.dis
${CROSS_COMPILE}gcc "${bare[@]}" -O2 -mrelax -DHARTS="$N" -DRUNS="$RUNS" -c "$src/bare.c" -o bare.o
${CROSS_COMPILE}gcc "${bare[@]}" -static -nostdlib -Wl,--relax,--no-relax-gp,--build-id=none,-T,"$src/bare.ld" \
    "$src/boot.S" bare-dhry_1.c.o bare-dhry_2.c.o bare-strings.S.o bare-port.c.o bare.o -o bare.elf
${CROSS_COMPILE}objdump -d bare.elf >bare.dis
${CROSS_COMPILE}objcopy -O binary bare.elf "$images/dhry-$N-$RUNS.bin"
