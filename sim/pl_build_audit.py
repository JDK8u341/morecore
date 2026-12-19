#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Fail closed on partial, copied or incompatible PL build observations."""
import argparse
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
import re
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"scripts"))
from pl_build_results import accept, audit


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path)
    parser.add_argument("kit", type=Path)
    parser.add_argument("status", type=Path)
    parser.add_argument("log", type=Path, help="one real pl-series.sh single-run log")
    args = parser.parse_args()
    raw = args.log.read_text(encoding="utf-8-sig")
    if len(audit(raw)[2]) != 1:
        parser.error("supply exactly one uncached build")
    count = 0

    def reject(paths, expected):
        nonlocal count
        try:
            with redirect_stdout(StringIO()):
                accept(args.runtime, paths, args.kit, [args.status])
        except ValueError as e:
            if expected not in str(e):
                raise
            count += 1
        else:
            raise AssertionError("accepted invalid evidence: "+expected)

    reject([args.log], "need three")
    reject([args.log]*3, "reused measurement")
    with TemporaryDirectory(prefix="mc-build-test-") as tmp:
        test = Path(tmp)/"test.log"

        def edit(pattern, value, message, pair=False):
            changed, n = re.subn(pattern, value, raw, count=1, flags=re.M)
            if not n or changed == raw:
                raise AssertionError("missing input: "+pattern)
            test.write_text(changed)
            reject([args.log, test] if pair else [test], message)

        test.write_text("MemTotal: 101 kB\nunrelated monitor preface\n"+raw)
        reject([test], "need three")
        edit(r"^SERIES PASS.*", "", "incomplete series")
        edit(r"^RUN_ID .*$", "RUN_ID invalid", "reused measurement")
        edit(r"^RUN_ID .*$", "RUN_ID 12345678-1234-4000-8000-000000000001", "reused measurement", True)
        edit(r"boot=[0-9a-f-]{36}", "boot=12345678-1234-4000-8000-000000000002", "PL boot missing")
        edit(r"timebase_hex=\w+", "timebase_hex=00000001", "wrong target clock")
        edit(r"spread=([YN])", lambda m: "spread="+("Y" if m[1]=="N" else "N"),
             "cannot merge", True)
        edit(r"^Linux morecore .*", "Linux another-board", "missing PL kernel")
        edit(r"^([a-f0-9]{64})(?=  /\S*/cc1$)", "0"*64, "kit mismatch")
        edit(r"^MemTotal:.+$", "MemTotal: 524288 kB", "PL memory size")
        edit(r"^SwapTotal:.+$", "SwapTotal: 1024 kB", "memory or swap")
        edit(r"min_kib=\d+", "min_kib=0", "memory measurements")
        edit(r"^earlycon=.+$", "earlycon=sbi console=ttyS0", "kernel command line")
        edit(r"^(tmpfs|/dev/mcd0|overlay) +\d+ ", r"\1 4096 ", "filesystem changed")
        if re.search(r"^overlay +\d+", raw, re.M):
            edit(r"^overlay (.+) /$", r"overlay \1 /elsewhere", "filesystem changed")
            edit(r"^overlay ", "/dev/mcd0 ", "filesystem changed")
        edit(r"^PL host=morecore ", "PL host=another ", "compiler host")
        edit(r"cc_count=34 ", "cc_count=33 ", "build count")
        edit(r"links=2 ", "links=1 ", "build count")
        edit(r"^EXEC tag=.*$", "EXEC tag=wrong", "execution check")
        edit(r"^PL_LUA PASS$", "PL_LUA incomplete", "completion")
        edit(r"^WALL .* status=0$", lambda m: m[0][:-1]+"1", "command failed")
        edit(r"^LUA [a-f0-9]{64}$", "LUA "+"1"*64, "wrong Lua input")
        edit(r"^SERIES jobs=(\d+)", "SERIES jobs=55", "configuration changed")
        edit(r"jobs=(\d+) cache=off", r"jobs=\1 cache=warm", "uncached 26-hart")
    print(f"Build audit PASS {count} negative checks, original unchanged")


if __name__ == "__main__":
    main()
