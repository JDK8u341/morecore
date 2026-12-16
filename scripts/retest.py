#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Repeat the all-core benchmark on a running PL Linux without reloading it.

Run with the PYNQ Python interpreter on ARM. Detach interactive console users
first. --raw also prints the timestamps understood by scripts/score.py.
"""
import argparse
from pathlib import Path
import re
import statistics
import sys
import time

from score import TARGET_DMIPS, check, linux


def measure(mc, repeat, raw):
    n = mc.n
    check(1 < n == mc.info["harts"] <= 32, "invalid physical core count")
    print("Bitstream", mc.info["bitstream_sha256"])
    print(mc.run("uname -a && cat /proc/cmdline").strip())
    check(mc.run("cat /sys/devices/system/cpu/online").strip() == f"0-{n-1}",
          "not all cores are online")
    clock = mc.clock()
    print(clock)
    match = re.search(r"clock=([0-9.]+) MHz", clock)
    check(match, "missing ARM clock measurement")
    hz = float(match[1]) * 1e6
    check(hz > 160e6 and abs(hz / mc.info["timebase"] - 1) < 0.001, "unexpected clock")
    values = []
    for trial in range(1, repeat + 1):
        start = time.monotonic()
        out = mc.benchmark(n, 3000000)
        wall = time.monotonic() - start
        if raw:
            print(out.rstrip())
        records = list(linux(out))
        check(len(records) == 1, "expected one benchmark per trial")
        workers, runs, status, elapsed, overlap, score = records[0]
        check((workers, runs, status) == (n, 3000000, "PASS"), "invalid full-machine workload")
        check(0 < elapsed <= wall * 1.01, "guest clock exceeds independent ARM time")
        values.append(score)
        print(f"Trial {trial}/{repeat}   {score:.3f} DMIPS   PL {elapsed:.6f} s   "
              f"overlap {overlap:.6f} s   ARM {wall:.6f} s", flush=True)
    check(mc.run("cat /sys/devices/system/cpu/online").strip() == f"0-{n-1}",
          "online core count changed")
    mid = statistics.median(values)
    hit = sum(x >= TARGET_DMIPS for x in values)
    verdict = "PASS" if mid >= TARGET_DMIPS else "BELOW TARGET"
    print(f"{verdict}  Linux x{n}   min {min(values):.3f}   median {mid:.3f}   "
          f"max {max(values):.3f} DMIPS   {hit}/{repeat} at or above {TARGET_DMIPS}")
    return mid >= TARGET_DMIPS


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--release", type=Path, default=Path(__file__).resolve().parent)
    p.add_argument("--repeat", type=int, default=15)
    p.add_argument("--raw", action="store_true")
    args = p.parse_args()
    if not 1 <= args.repeat <= 1000:
        p.error("repeat must be between 1 and 1000")
    folder = args.release.resolve(strict=True)
    sys.path.insert(0, str(folder))
    from morecore import MoreCore
    return 0 if measure(MoreCore(folder), args.repeat, args.raw) else 1


if __name__ == "__main__":
    sys.exit(main())
