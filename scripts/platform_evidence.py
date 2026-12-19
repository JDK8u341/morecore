#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Recompute full-machine Linux throughput from the MoreCore OS timestamps.

Export only audited numeric evidence and bitstream identity. No console
transcript, host address, paths or keys are included.
"""
import argparse
from collections import defaultdict
import json
import math
from pathlib import Path
import re
import statistics

from evidence import MIN_TRIALS, WORKERS, TRIALS, save, read
from score import STAMP, HEADER, check, linux, window

FIELDS = (*TRIALS, "arm_wall_s", "nominal_hz", "measured_hz", "bitstream_sha256")
RECORD = re.compile(r"^Trial (\d+)/(\d+) +([\d.]+) DMIPS +PL ([\d.]+) s +"
                    r"overlap ([\d.]+) s +ARM ([\d.]+) s$", re.M)


def capture(folder, log, implementation):
    meta = json.loads(implementation.read_text())
    text = log.read_text()
    sha = meta["bitstream_sha256"]
    n, hz = meta["harts"], meta["timebase"]
    check(meta["passed"] and meta["os"] == "MoreCore OS" and meta["default_tick"] == 25,
          "invalid hardware record")
    check(text.startswith(f"Bitstream {sha}\n") and "mc_local_first" in text and
          ("skew_tick=1" in text) == meta["skew_tick"], "wrong OS or bitstream")
    actual = re.findall(r"clock=([\d.]+) MHz", text)
    check(len(actual) == 1, "missing ARM clock measurement")
    measured = round(float(actual[0])*1e6)
    headers = list(HEADER.finditer(text))
    summary = list(RECORD.finditer(text))
    check(len(headers) == len(summary) >= MIN_TRIALS, "use --repeat 15 --raw")
    rows, cpus = [], []
    for i, (count, iterations, status, wall, overlap, rate) in enumerate(linux(text)):
        check((count, iterations, status) == (n, 3000000, "PASS"), "unexpected benchmark")
        end = headers[i+1].start() if i+1 < len(headers) else len(text)
        start = headers[i].end()
        check(start < summary[i].start() < end, "interleaved trials")
        number, total, printed, seconds, common, arm = summary[i].groups()
        check((int(number), int(total)) == (i+1, len(headers)), "trial sequence")
        check((printed, seconds, common) == (f"{rate:.3f}", f"{wall:.6f}", f"{overlap:.6f}"),
              "inconsistent trial summary")
        stamps = sorted(tuple(map(int, s)) for s in STAMP.findall(text[start:end]))
        key = (25, i+1, n, iterations)
        cpus.extend((*key, *stamp) for stamp in stamps)
        rows.append((*key, 10**9, *window(stamps, n), f"{rate:.6f}", arm, hz, measured, sha))
    folder.mkdir(parents=True, exist_ok=True)
    save(folder / "os-workers.csv", WORKERS, cpus)
    save(folder / "os-trials.csv", FIELDS, rows)


def replay(folder):
    data = defaultdict(list)
    for row in read(folder/"os-workers.csv", WORKERS):
        tick, trial, n, iterations, cpu, start, end = map(int, row)
        check(end > start >= 0, "invalid CPU times")
        data[tick, trial, n, iterations].append((cpu, start, end))
    scores = []
    identity = set()
    for row in read(folder/"os-trials.csv", FIELDS):
        tick, trial, n, iterations, units, wall, common, shortest = map(int, row[:8])
        score, arm, hz, measured, sha = row[8:]
        check(tick == 25 and trial == len(scores)+1 and 1 < n <= 32, "trial metadata")
        check(iterations == 3000000 and units == 10**9, "workload")
        spans = data.pop((tick, trial, n, iterations), [])
        check(window(spans, n) == (wall, common, shortest), "wrong timing window")
        check(math.isfinite(float(arm)) and shortest >= 2*units and wall/units <= 1.01*float(arm),
              "ARM cross-check")
        check(int(hz) > 160000000 and abs(int(measured)/int(hz)-1) < 0.001, "clock")
        check(re.fullmatch("[0-9a-f]{64}", sha), "invalid bitstream digest")
        identity.add((n, hz, measured, sha))
        rate = n*iterations*units/wall/1757
        check(f"{rate:.6f}" == score, "score differs from CPU times")
        scores.append(rate)
    check(len(identity) == 1 and not data and len(scores) >= MIN_TRIALS, "incomplete evidence")
    n, hz, measured, sha = identity.pop()
    print(f"Bitstream {sha} nominal {hz} measured {measured} Hz")
    print(f"MoreCore OS 25 Hz x{n}, {len(scores)} trials, min {min(scores):.3f} "
          f"median {statistics.median(scores):.3f} max {max(scores):.3f} DMIPS")
    return scores


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--folder", type=Path, default=Path(__file__).resolve().parents[1]/"docs/measurements")
    cli.add_argument("--capture", type=Path, nargs=2, metavar=("RAW_LOG", "IMPLEMENTATION_JSON"))
    a = cli.parse_args()
    if a.capture:
        capture(a.folder, *a.capture)
    replay(a.folder)
