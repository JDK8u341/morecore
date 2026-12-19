#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Rebuild the shipped Linux Dhrystone, inspect direct calls, and build the
# three string-library/builtin controls. Never change the production images.
set -euo pipefail
export MC_BUILD=${MC_BUILD:-$HOME/mc-platform} MC_ABI=ilp32d
source "$(dirname "$0")/env.sh"
[[ $# == 2 ]] || { echo "usage: $0 runtime/images/initramfs.cpio.gz NEW_DIRECTORY" >&2; exit 2; }
archive=$(realpath -e "$1")
mkdir -- "$2"
out=$(realpath "$2")
mkdir "$out/bin" "$out/images"
ln -s "$(realpath -e "$B/sysrootd")" "$out/sysrootd"
install -m755 "$MC/scripts/mc-gcc" "$out/bin/"
cd "$out"
bin="$out/bin/mc-gcc"
"$bin" --version | sed -n '1p'
MC_BUILD=$out MC_IMAGES=$out/images bash "$MC/scripts/bench.sh"
opts=(-O3 -fno-inline -fno-lto -fno-ipa-cp -fno-ipa-icf -fno-ipa-sra -mrelax -fno-builtin)
echo "Control flags: ${opts[*]}"
for f in dhry_1 dhry_2 port linux; do
    "$bin" "${opts[@]}" -c "$MC/sw/dhry/$f.c" -o "$f.o"
done
link_control() {
    local label=$1
    shift
    "$bin" -Wl,--relax,-Map="$label.map" "$@" -o "$label.elf"
    "${CROSS_COMPILE}strip" -o "dhrystone-$label" "$label.elf"
    "${CROSS_COMPILE}objdump" -d "$label.elf" >"$label.dis"
}
link_control musl dhry_1.o dhry_2.o port.o linux.o
link_control asm dhry_1.o dhry_2.o bench/linux-strings.S.o port.o linux.o
link_control builtin bench/linux-dhry_1.c.o bench/linux-dhry_2.c.o bench/linux-port.c.o bench/linux.o
PYTHONPATH="$MC/scripts" python3 -B - "$archive" <<'PY'
from pathlib import Path
import re
import sys
from mc_cpio import binaries

programs = [b for name, b in binaries(Path(sys.argv[1])) if name == 'bin/dhrystone']
if programs != [Path('images/dhrystone').read_bytes()]:
    raise ValueError("shipped binary differs from the rebuild")
edges = {
    'dhry': ['Proc_1', 'Proc_2', 'Proc_4', 'Proc_5', 'Proc_7', 'Proc_8', 'Func_1', 'Func_2'],
    'Proc_1': ['Proc_3', 'Proc_6', 'Proc_7'], 'Proc_3': ['Proc_7'],
    'Proc_6': ['Func_3'], 'Func_2': ['Func_1', 'strcmp'],
}
for path in ('bench/linux.dis', 'musl.dis', 'asm.dis', 'builtin.dis'):
    blocks = re.split(r'^[0-9a-f]+ <([^>]+)>:\n', Path(path).read_text(), flags=re.M)
    bodies = dict(zip(blocks[1::2], blocks[2::2]))
    for func, targets in edges.items():
        calls = re.findall(r'\b(?:j|jal)\s+[0-9a-f]+ <([^>]+)>', bodies[func])
        if not all(target in bodies and target in calls for target in targets):
            raise ValueError(f"{path}: {func} expected {targets}, found {calls}")
        if func == 'dhry':
            copies = calls.count('strcpy')
            if copies != (4 if path in ('musl.dis', 'asm.dis') else 0):
                raise ValueError(f"{path}: unexpected strcpy call count {copies}")
            print(path, 'direct strcpy call sites in dhry:', copies)
    print(path, 'PASS separate Proc_1..8, Func_1..3 and strcmp calls')
PY
sha256sum images/dhrystone dhrystone-musl dhrystone-asm dhrystone-builtin
