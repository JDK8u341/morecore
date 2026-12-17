#!/usr/bin/env python3
"""Audit the board's raw start/end stamps, then compute aggregate Dhrystone.

Do not add separate single-core scores. Every scored run must have
overlapping CPU windows, a complete affinity/validation log and a minimum
duration on every participating CPU. Report failed and partial runs too.
"""
import argparse
import csv
from collections import defaultdict
from pathlib import Path
import re
import statistics
import sys

TARGET_DMIPS = 2000
HEADER = re.compile(r"Dhrystone 2\.1 Linux RV32, (\d+) workers, (\d+) runs each")
STAMP = re.compile(r"cpu\s+(\d+) start_ns=(\d+) end_ns=(\d+) checked")
SCORE = re.compile(r"DHRY (PASS|SHORT) total=(\d+) elapsed_ns=(\d+) overlap_ns=(\d+) "
                   r"Dhrystones/s=(\d+) DMIPS=([\d.]+)")
BARE = re.compile(r"DHRY PASS iterations=0x([\da-f]+) cycles=0x([\da-f]+) overlap=0x([\da-f]+)")
HART = re.compile(r"hart ([\da-f]+) ([\da-f]+) ([\da-f]+)")


def check(ok, msg):
    if not ok:
        raise ValueError(msg)


def window(stamps, n):
    check(n > 0 and sorted(i for i, _, _ in stamps) == list(range(n)), "CPU ID set")
    starts = [a for _, a, _ in stamps]
    ends = [b for _, _, b in stamps]
    elapsed = max(ends) - min(starts)
    overlap = min(ends) - max(starts)
    check(elapsed >= overlap > 0, "workers did not all overlap")
    return elapsed, overlap, min(b-a for _, a, b in stamps)


def linux(text):
    jobs = list(HEADER.finditer(text))
    for i, match in enumerate(jobs):
        n, runs = map(int, match.groups())
        block = text[match.end():jobs[i+1].start() if i+1 < len(jobs) else len(text)]
        result = SCORE.search(block)
        if not result:
            yield n, runs, "FAIL" if "DHRY FAIL" in block else "INCOMPLETE", 0, 0, 0
            continue
        check("DHRY FAIL" not in block and len(SCORE.findall(block)) == 1, "conflicting results")
        elapsed, overlap, shortest = window([tuple(map(int, s)) for s in STAMP.findall(block)], n)
        dps = n*runs*1_000_000_000//elapsed
        check([n*runs, elapsed, overlap, dps] == list(map(int, result.groups()[1:5])), "timer mismatch")
        check(dps*1000//1757 == round(float(result.group(6))*1000), "DMIPS mismatch")
        check((shortest >= 2_000_000_000) == (result.group(1) == "PASS"), "duration mismatch")
        yield n, runs, result.group(1), elapsed/1e9, overlap/1e9, n*runs*1e9/elapsed/1757


def bare(text, hz):
    to_ints = lambda g: tuple(int(s, 16) for s in g)
    for block in text.split("Dhrystone 2.1 bare")[1:]:
        match = BARE.search(block)
        if not match:
            yield 0, 0, "FAIL" if "DHRY FAIL" in block else "INCOMPLETE", 0, 0, 0
            continue
        total, clock_count, common = to_ints(match.groups())
        spans = [to_ints(s) for s in HART.findall(block)]
        n = len(spans)
        elapsed, overlap, shortest = window(spans, n)
        check(total % n == 0 and (elapsed, overlap) == (clock_count, common), "cycle count mismatch")
        yield n, total//n, "PASS" if shortest >= 2*hz else "SHORT", elapsed/hz, overlap/hz, total*hz/elapsed/1757


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("logs", type=Path, nargs="+")
    p.add_argument("--clock", type=Path, help="board qualification log with measured MHz for bare-metal only")
    p.add_argument("--csv", type=Path)
    p.add_argument("--require", type=float, help="require every multicore run to pass and exceed this value")
    args = p.parse_args()
    hz = None
    if args.clock:
        match = re.search(r"clock=([\d.]+) MHz", args.clock.read_text())
        check(match is not None, "missing reference clock")
        hz = float(match.group(1))*1e6
    rows, groups = [], defaultdict(list)
    passing = True
    multicore = 0
    for path in args.logs:
        text = path.read_text(errors="replace")
        if "Dhrystone 2.1 bare" in text:
            check(hz is not None, "supply --clock with a bare-metal log")
        seen = 0
        for label, items in (("Linux", linux(text)), ("bare", bare(text, hz))):
            for k, (n, runs, status, secs, common, dmips) in enumerate(items, 1):
                seen += 1
                values = groups[label, n, runs]
                values.append(dmips if status == "PASS" else None)
                if n != 1:
                    multicore += 1
                    passing &= status == "PASS" and dmips > (args.require or 0)
                result = [f"{secs:.9f}", f"{common:.9f}", f"{dmips:.3f}"] if secs else ["","",""]
                rows.append([path.name, k, label, n, runs, status, *result])
        check(seen, f"no benchmark blocks in {path}")
    if args.csv:
        with args.csv.open("w", newline="") as f:
            out = csv.writer(f)
            out.writerow(["log","run","mode","workers","runs_per_cpu","status","wall_s","overlap_s","DMIPS"])
            out.writerows(rows)
    for (label, n, count), values in groups.items():
        valid = [v for v in values if v is not None]
        prefix = f"{label} {n} x {count}, {len(valid)}/{len(values)} valid"
        if valid:
            print(f"{prefix}, min {min(valid):.3f} median {statistics.median(valid):.3f} max {max(valid):.3f} DMIPS")
        else:
            print(prefix)
    if args.require is not None and not (passing and multicore):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
