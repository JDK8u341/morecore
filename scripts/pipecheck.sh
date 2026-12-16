#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
work="$B/pipecheck"
mkdir -p "$work"
cd "$work"
blocks=${PIPE_BLOCKS:-64}
(( blocks > 0 && blocks <= 256 ))
bytes=$((blocks*256))
python3 "$MC/scripts/pipecheck.py" "${PIPE_SEED:-0x47503230}" "$blocks" > pipe_body.S
flags=(-static -nostdlib -mabi=ilp32 -march=rv32ima_zicsr_zifencei -mno-relax
       -Wl,--build-id=none,--no-relax -DRECORD_BYTES="$bytes")
${CROSS_COMPILE}gcc "${flags[@]}" "$MC/sw/pipe_ref.S" pipe_body.S -o qemu.elf
${CROSS_COMPILE}objcopy -O binary -j .pipe qemu.elf pipe.code
test -s pipe.code
qemu-riscv32 ./qemu.elf > pipe.dat
[[ $(stat -c%s pipe.dat) == "$bytes" ]]
echo "QEMU golden, $blocks blocks x 16 passes, $bytes bytes checked per hart"
sha256sum pipe.code pipe.dat
for n in "${@:-${N:-22}}"; do
    [[ "$n" =~ ^[0-9]+$ && $n -ge 1 && $n -le 32 ]]
    ${CROSS_COMPILE}gcc "${flags[@]}" -DHARTS="$n" -DPIPE_ORACLE \
        -Wl,-T,"$MC/sw/bare.ld" "$MC/sw/mcheck.S" -o "pipe-$n.elf"
    ${CROSS_COMPILE}objcopy -O binary "pipe-$n.elf" "$MC/images/pipe-$n.bin"
done
if [[ -n ${N:-} && ${SIM:-1} == 1 ]]; then
    CYCLES=160000000 "$B/bin/sim$N" "0x80000000:$MC/images/pipe-$N.bin"
fi
