#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$B"
python3 "$MC/scripts/mcheck.py" mcheck.dat
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 \
 -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,"$MC/sw/bare.ld" "$MC/sw/mcheck.S" -o mcheck.elf
${CROSS_COMPILE}objcopy -O binary mcheck.elf "$MC/images/mcheck.bin"
for n in "${@:-${N:-26}}"; do
    [[ "$n" =~ ^[0-9]+$ && $n -ge 1 && $n -le 32 ]]
    ${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 -DHARTS="$n" \
        -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,"$MC/sw/bare.ld" "$MC/sw/mcheck.S" -o "mcheck-$n.elf"
    ${CROSS_COMPILE}objcopy -O binary "mcheck-$n.elf" "$MC/images/mcheck-$n.bin"
done
if [ -n "${N:-}" ] && [ "${SIM:-1}" = 1 ]; then
    CYCLES=30000000 "$B/bin/sim$N" "0x80000000:$MC/images/mcheck.bin"
fi
