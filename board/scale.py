#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Measure the same guest workload at several worker counts, with PS sampling.

Run under the PYNQ interpreter with an already running MoreCore Linux guest.
This uses the same console as interactive sessions. Detach those sessions first.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import subprocess
import time
from morecore import MoreCore


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("workers", type=int, nargs="*", help="list of active Linux workers")
    p.add_argument("--repeat", type=int, default=1, help="reverse order on alternate passes")
    p.add_argument("--release", type=Path, default=Path(__file__).resolve().parent)
    args = p.parse_args()
    mc = MoreCore(args.release)
    counts = args.workers or sorted(set([1, mc.n] + list(range(4, mc.n, 4))))
    if not (all(1 <= n <= mc.n for n in counts) and 1 <= args.repeat <= 100):
        p.error("invalid workers or repeat count")
    print("PL", mc.info["bitstream_sha256"], mc.n)
    print(mc.status())
    print(mc.clock())
    print(mc.run("uname -a; cat /sys/devices/system/cpu/online /proc/cmdline"))

    def sample(count):
        return mc._host("./mcctl", "sample", str(count), privileged=True).strip()

    print("idle", sample(9000), flush=True)
    with ThreadPoolExecutor(max_workers=1) as pool:
        for turn in range(args.repeat):
            for workers in (counts if turn % 2 == 0 else counts[::-1]):
                start = time.monotonic()
                job = pool.submit(mc.benchmark, workers)
                time.sleep(2)
                data = sample(24000)
                ended = job.done()
                out = job.result(timeout=360)
                wall = time.monotonic() - start
                print("Workers", workers, data)
                print(out)
                print("ARM monotonic %.6f s" % wall, flush=True)
                elapsed = re.search(r"DHRY PASS total=(\d+) elapsed_ns=(\d+)", out)
                if not elapsed or int(elapsed[1]) != workers*3000000 or int(elapsed[2]) > wall*1.01e9:
                    raise RuntimeError("invalid run or guest clock")
                if ended:
                    raise RuntimeError("sampling outlasted benchmark")
    print(mc.status())


if __name__ == "__main__":
    main()
