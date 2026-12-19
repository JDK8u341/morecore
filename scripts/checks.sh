#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MC"
images=${MC_IMAGES:-$MC/images}
mkdir -p "$images"
"$B/bin/mc-gcc" -Wall -Wextra -Werror -O2 -march=rv32imafd_zicsr_zifencei \
    sw/smpcheck.c sw/fpctx.S -o "$B/smpcheck"
${CROSS_COMPILE}strip -o "$images/smpcheck" "$B/smpcheck"
"$B/bin/mc-gcc" -Wall -Wextra -Werror -O2 -pthread sw/vmcheck.c -o "$B/vmcheck"
${CROSS_COMPILE}strip -o "$images/vmcheck" "$B/vmcheck"
"$B/bin/mc-gcc" -Wall -Wextra -Werror -O2 sw/clockcheck.c -o "$B/clockcheck"
${CROSS_COMPILE}strip -o "$images/clockcheck" "$B/clockcheck"
"$B/bin/mc-gcc" -Wall -Wextra -Werror -O2 -pthread sw/handoff.c -o "$B/handoff"
${CROSS_COMPILE}strip -o "$images/handoff" "$B/handoff"
if [[ ${MC_PLATFORM:-0} == 1 ]]; then
    "$B/bin/mc-gcc" -Wall -Wextra -Werror -O2 -pthread sw/ptecheck.c -o "$B/ptecheck"
    ${CROSS_COMPILE}strip -o "$images/ptecheck" "$B/ptecheck"
    "$B/bin/mc-gcc" -Wall -Wextra -Werror -O2 -pthread sw/schedcheck.c -o "$B/schedcheck"
    ${CROSS_COMPILE}strip -o "$images/schedcheck" "$B/schedcheck"
fi
if [ "$MC_ABI" = ilp32d ]; then
    "$B/bin/mc-gcc" -O2 -frounding-math -fno-math-errno -Wall -Wextra -Werror \
        sw/fpcheck.c -o "$B/fpcheck"
    ${CROSS_COMPILE}strip -o "$images/fpcheck" "$B/fpcheck"
    ${CROSS_COMPILE}objdump -d "$B/fpcheck" > "$B/fpcheck.dis"
    for op in fmadd.s fmadd.d fsqrt.d fsqrt.s fdiv.d; do
        grep -q -F "$op" "$B/fpcheck.dis"
    done
    qemu-riscv32 "$images/fpcheck"
    "$B/bin/mc-gcc" -O2 -Wall -Wextra -Werror sw/fpbench.c sw/fd_loop.S -o "$B/fpbench"
    ${CROSS_COMPILE}strip -o "$images/fpbench" "$B/fpbench"
    ${CROSS_COMPILE}objdump -d --disassemble=fd_loop "$B/fpbench" > "$B/fpbench.dis"
    for suffix in s d; do
        [[ $(grep -c -w "fmadd\.$suffix" "$B/fpbench.dis") -eq 64 ]]
    done
fi
python3 scripts/images.py
