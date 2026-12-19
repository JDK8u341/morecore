#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Audit the reference 26-core compute, matrix and FMA qualification."""
import argparse
import json
import re
import statistics
from math import isfinite
from pathlib import Path
from evidence import read, save
from score import check, window

MATRIX = tuple(("n harts pass checked compute_ms release_ms dispatch_ms with_pack_ms "
                "arm_reference_ms million_mac_s").split())
AFFINE = tuple(("mib harts rounds open_ms close_ms trial checked compute_ms release_ms "
                "arm_fill_ms arm_verify_ms wall_s with_arm_s million_updates_s").split())
FMA = tuple("trial harts loops instructions elapsed_ns overlap_ns MFLOPS".split())
FILES = {"matrix": MATRIX, "affine": AFFINE, "fma": FMA}


def capture(prefix):
    def lines(suffix):
        return Path(f"{prefix}.{suffix}.log").read_text().splitlines()

    result = {key: [] for key in FILES}
    for line in lines("matrix"):
        check(line.startswith("MATMUL PASS "), "missing matrix validation")
        values = dict(item.split("=") for item in line.split()[2:])
        check(set(values) == set(MATRIX), "matrix columns")
        result["matrix"].append([values[k] for k in MATRIX])
    for line in lines("scaling"):
        info = json.loads(line)
        for n, entry in enumerate(info.pop("passes"), 1):
            row = dict(info, trial=n, **entry)
            check(set(row) == set(AFFINE), "integer columns")
            result["affine"].append([str(row[k]) for k in AFFINE])
    times = []
    for line in lines("fp-repeat"):
        stamp = re.fullmatch(r"FMA hart=(\d+) begin=(\d+) end=(\d+)", line)
        if stamp:
            times.append(tuple(map(int, stamp.groups())))
            continue
        data = re.fullmatch(r"FMA PASS (\d+) CPUs loops=(\d+) instructions=(\d+) "
                            r"elapsed_ns=(\d+) overlap_ns=(\d+) MFLOPS=(\d+\.\d{3})", line)
        check(data, "incomplete FMA output")
        elapsed, overlap, _ = window(times, int(data[1]))
        check((elapsed, overlap) == (int(data[4]), int(data[5])), "incorrect FMA timing")
        times.clear()
        result["fma"].append([str(len(result["fma"])+1), *data.groups()])
    check(not times, "missing FMA summary")
    return result


def verify_rate(work, ms, rate):
    # Both the elapsed milliseconds and rate have been rounded to 0.001.
    check(ms > 0.0005 and work/((ms+0.0005)*1000)-0.0005 <= rate <=
          work/((ms-0.0005)*1000)+0.0005, "inconsistent rate")


def audit(rows):
    for group in rows.values():
        for row in group:
            check(all(isfinite(float(v)) and float(v) > 0 for v in row), "invalid measurement")
    want = {(size, h, trial) for size in (104, 208, 416, 512) for h in (1, 4, 8, 13, 26)
            for trial in (1, 2) if (size, h) != (512, 1)}
    for row in rows["matrix"]:
        n, h, trial, checked = map(int, row[:4])
        check((n, h, trial) in want and n*n == checked, "unexpected matrix run")
        want.remove((n, h, trial))
        compute, release, dispatch, packed, _, rate = map(float, row[4:])
        check(packed >= dispatch >= compute+release-0.01, "invalid matrix times")
        verify_rate(n**3, compute, rate)
    check(not want, "missing matrix run")
    want = {(mib, h, rounds, trial) for mib, h, rounds in
            ((1, 1, 256), (1, 4, 256), (1, 26, 256), (4, 26, 64), (4, 26, 256), (4, 26, 512))
            for trial in (1, 2)}
    for row in rows["affine"]:
        job = tuple(map(int, row[:3])) + (int(row[5]),)
        count = int(row[6])
        check(job in want and count == job[0]*262144, "unexpected integer run")
        want.remove(job)
        compute, release, fill, verify, wall, total, rate = map(float, row[7:])
        check(abs((total-wall)*1000-fill-verify) < 0.005 and wall*1000 >= compute+release-0.01,
              "invalid integer times")
        verify_rate(count*job[2], compute, rate)
    check(not want, "missing integer run")
    check(len(rows["fma"]) == 10, "missing FMA run")
    for trial, row in enumerate(rows["fma"], 1):
        t, h, loops, count, elapsed, overlap = map(int, row[:6])
        check((t, h, loops) == (trial, 26, 4096 if trial <= 7 else 16384), "FMA workload")
        check(elapsed >= overlap > 0 and count == h*loops*128, "FMA times or count")
        check(row[6] == f"{(count*2000000//elapsed)/1000:.3f}", "FMA throughput")
    print("PASS: 38 matrices, 12 integer transforms, 10 FMA runs")
    for length in ("4096", "16384"):
        scores = [float(r[6]) for r in rows["fma"] if r[2] == length]
        print(f"FMA 26 x {length}, {len(scores)} trials, median {statistics.median(scores)} MFLOPS")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--folder", type=Path, default=Path(__file__).resolve().parents[1]/"docs/measurements")
    cli.add_argument("--capture", type=Path, help="prefix of .matrix, .scaling and .fp-repeat logs")
    args = cli.parse_args()
    if args.capture:
        values = capture(args.capture)
        audit(values)
        args.folder.mkdir(parents=True, exist_ok=True)
        for name, fields in FILES.items():
            save(args.folder / f"os-{name}.csv", fields, values[name])
    else:
        audit({n: list(read(args.folder/f"os-{n}.csv", f)) for n, f in FILES.items()})
