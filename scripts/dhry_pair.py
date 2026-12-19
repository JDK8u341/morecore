#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Run two already-built PL binaries on one boot. Invoke on the PYNQ host."""
import argparse
from contextlib import ExitStack
from pathlib import Path
import re
import sys
import time


def compare(mc, output, bins, check, linux):
    n = mc.n
    check(n == mc.info["harts"] == 26, "expected 26 physical cores")

    def identity():
        return mc.run("cat /proc/sys/kernel/random/boot_id /sys/devices/system/cpu/online"
                      " && sha256sum " + " ".join(bins.values())).strip().splitlines()

    ids = identity()
    check(len(ids) == 4 and ids[1] == "0-25" and ids[2][:64] != ids[3][:64],
          "CPU set or executable mismatch")
    uname = mc.run("uname -a && cat /proc/cmdline").strip()
    clock = mc.clock().strip()
    match = re.search(r"clock=([0-9.]+) MHz", clock)
    check(match and abs(float(match[1])*1e6 / mc.info["timebase"] - 1) < 0.001, "clock mismatch")
    with ExitStack() as stack:
        logs = {}
        for name, path in bins.items():
            log = logs[name] = stack.enter_context((output / f"{name}.log").open("x", buffering=1))
            print("Bitstream", mc.info["bitstream_sha256"], file=log)
            print(uname, clock, "Boot " + ids[0], sep="\n", file=log)
            line, = [e for e in ids[2:] if e.endswith("  " + path)]
            print("Executable", line, file=log)
        for i in range(1, 16):
            for name in (list(bins) if i % 2 else list(reversed(bins))):
                start = time.monotonic()
                text = mc.run(f"{bins[name]} {n} 3000000", timeout=360)
                wall = time.monotonic() - start
                print(text.rstrip(), file=logs[name])
                record, = linux(text)
                count, runs, status, elapsed, overlap, score = record
                check((count, runs, status) == (n, 3000000, "PASS"), "bad measurement")
                check(0 < elapsed <= wall*1.01, "independent clock check")
                summary = (f"Trial {i}/15   {score:.3f} DMIPS   PL {elapsed:.6f} s   "
                           f"overlap {overlap:.6f} s   ARM {wall:.6f} s")
                print(summary, file=logs[name])
                print(name, summary, flush=True)
        check(identity() == ids, "boot, CPU set or executable changed")
        for log in logs.values():
            print("Pair complete", file=log)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("runtime", type=Path)
    cli.add_argument("output", type=Path)
    cli.add_argument("pl_directory", help="directory under /tmp on PL with dhrystone-* controls")
    cli.add_argument("--cross", action="store_true", help="run the other two string controls")
    args = cli.parse_args()
    if not re.fullmatch(r"/tmp/(?:[A-Za-z0-9_-]+/)*[A-Za-z0-9_-]+", args.pl_directory):
        cli.error("use an absolute path under /tmp without spaces or dots")
    folder = args.runtime.resolve(strict=True)
    sys.path.insert(0, str(folder))
    from morecore import MoreCore
    from score import check, linux
    args.output.mkdir()
    base = args.pl_directory + "/dhrystone-"
    bins = ({"asm": base + "asm", "builtin": base + "builtin"} if args.cross else
            {"image": "/bin/dhrystone", "musl": base + "musl"})
    compare(MoreCore(folder), args.output, bins, check, linux)
