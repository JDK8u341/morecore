#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
mkdir -p "$B/isa"
cd "$B/isa"
isa=$S/riscv-tests-master/isa
cc=(${CROSS_COMPILE}gcc -Os -static -fno-pic -ffreestanding -nostdlib -mabi=ilp32
    -march=rv32imafd_zicsr_zifencei -Wl,--build-id=none,--no-relax,--no-warn-rwx-segments)
echo '.balign 4; jobs:' >cases.inc
: >binaries.inc
i=0
# Follow the rv32 Makefrags. The rv32ud directory includes an RV64-only
# move.S placeholder which is not in the upstream list of RV32 tests.
for suite in rv32u{i,m,a,f,d}; do
  cases=$(make -s -f "$isa/$suite/Makefrag" --eval "list: ; @echo \$("${suite}"_sc_tests)" list)
  for item in $cases; do
    src="$isa/$suite/$item.S"
    name="$suite-$item"
    "${cc[@]}" -I"$MC/sw/isa" -I"$isa/macros/scalar" -Wl,-T,"$MC/sw/isa/test.ld" \
        "$src" -o "$name.elf"
    ${CROSS_COMPILE}objcopy -O binary "$name.elf" "$name.bin"
    echo ".word desc$i, start$i, end$i" >> cases.inc
    echo "desc$i: .asciz \"$name\"; .balign 4; start$i: .incbin \"$name.bin\"; .balign 4; end$i:" >>binaries.inc
    i=$((i+1))
  done
done
test "$i" -gt 0
echo '.word 0' >>cases.inc
cat binaries.inc >>cases.inc
"${cc[@]}" -Wl,-T,"$MC/sw/bare.ld" "$MC/sw/isa/runner.S" -o isa.elf
${CROSS_COMPILE}objcopy -O binary isa.elf "$MC/images/isa.bin"
test "$(stat -c %s "$MC/images/isa.bin")" -lt 2097152
echo "$i RISC-V ISA tests"
if [ -n "${N:-}" ]; then
    CYCLES=20000000 "$B/bin/sim$N" "0x80000000:$MC/images/isa.bin"
fi
