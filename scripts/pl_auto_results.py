#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Verify pl-auto.sh and compare total elapsed time per product."""
from hashlib import sha256
from pathlib import Path
from statistics import median
import argparse
import csv
import re


def audit(text, binary, export=None):
    log = iter(text.strip().splitlines())
    digest = sha256(binary.read_bytes()).hexdigest()

    def expect(pattern):
        line = next(log, "")
        match = re.fullmatch(pattern, line)
        if not match:
            raise ValueError(f"unexpected auto test row {line!r}")
        return match.groups()

    expect(r"PL AUTO boot=[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}")
    expect(r"Cpus_allowed_list:\s+0-25")
    expect(digest + r"  \S+")
    rows = []
    checked = 0
    for calls in (1, 4):
        for n in (64, 104, 160, 208, 256, 320, 384, 416, 512):
            scores = {"auto": [], "26": []}
            auto = set()
            for r in range(1, 5):
                for mode in (("auto", "26") if r % 2 else ("26", "auto")):
                    expect(f"AUTO calls={calls} n={n} round={r} mode={mode}")
                    total = n*n*calls
                    h, begin, end, times = expect(
                        rf"GEMM PASS m={n} k={n} n={n} workers=(\d+) checked={total} "
                        r"setup_us=(\d+) close_us=(\d+) call_us=([\d,]+)")
                    h, begin, end = int(h), int(begin), int(end)
                    times = list(map(int, times.split(",")))
                    if (len(times) != calls or min(begin, end, *times) < 1 or
                            not 1 <= h <= 26 or (mode == "26" and h != 26)):
                        raise ValueError("invalid number of workers, calls or elapsed time")
                    if mode == "auto":
                        auto.add(h)
                    rows.append((calls, n, r, mode, h, begin, *times, *[""]*(4-calls), end, total, digest))
                    scores[mode].append((begin + sum(times) + end) / (1000*calls))
                    checked += total
            if len(auto) != 1:
                raise ValueError("inconsistent team selection")
            t, full = median(scores["auto"]), median(scores["26"])
            print(f"{calls} x {n}: auto={auto.pop()} {t:.3f} ms, x26 {full:.3f} ms, "
                  f"reduction={100*(1-t/full):.1f}%")
    expect("PL AUTO complete")
    if next(log, None) is not None:
        raise ValueError("unexpected trailing data")
    print(f"PASS {len(rows)} programs, {checked} checked outputs")
    if export:
        with export.open("x", encoding="ascii", newline="") as out:
            writer = csv.writer(out, lineterminator="\n")
            writer.writerow(("calls", "n", "round", "mode", "workers", "setup_us", "call1_us",
                             "call2_us", "call3_us", "call4_us", "close_us", "checked", "executable_sha256"))
            writer.writerows(rows)
    return rows


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("log", type=Path)
    cli.add_argument("binary", type=Path)
    cli.add_argument("--csv", type=Path)
    args = cli.parse_args()
    audit(args.log.read_text(encoding="utf-8-sig"), args.binary, args.csv)
