#!/bin/bash
# Cross-check all six register and immediate shifts on every hart.
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$B"
N=${N:-26}
[[ $N =~ ^[0-9]+$ && $N -ge 1 && $N -le 32 ]]
python3 - <<'PY'
import random,struct
r=random.Random(737912)
words=[0, 1, 0xffffffff, 0x80000000, 0x7fffffff, 0x80000001, 0xaaaaaaaa, 0x55555555]
words.extend(r.getrandbits(32) for _ in range(312))
with open("shifts.dat","wb") as out:
    for word in words:
        s=word if word<2**31 else word-2**32
        for k in range(32):
            b=(r.getrandbits(27)<<5)|k
            out.write(struct.pack("<5I",word,b,(word<<k)&0xffffffff,word>>k,(s>>k)&0xffffffff))
print("SHIFTS 320 operands x 32 counts x 6 opcodes = 61440 checks per hart")
PY
${CROSS_COMPILE}gcc -Os -static -ffreestanding -nostdlib -mabi=ilp32 -DSHIFT_ORACLE \
  -march=rv32ima_zicsr_zifencei -Wl,--build-id=none,-T,"$MC/sw/bare.ld" -DHARTS="$N" \
  "$MC/sw/mcheck.S" -o "shifts-$N.elf"
${CROSS_COMPILE}objcopy -O binary "shifts-$N.elf" "$MC/images/shifts-$N.bin"
if [ "${SIM:-1}" = 1 ]; then
    CYCLES=60000000 "$B/bin/sim$N" "0x80000000:$MC/images/shifts-$N.bin"
fi
