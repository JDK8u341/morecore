#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Export only numeric measurements and replay scores without a board or logs."""
import argparse
import csv
from collections import defaultdict
from pathlib import Path
import statistics

from score import HEADER, HART, STAMP, TARGET_DMIPS, check, linux, window


WORKERS = ("tick_hz", "trial", "cpus", "runs_per_cpu", "cpu", "start", "end")
TRIALS = ("tick_hz", "trial", "cpus", "runs_per_cpu", "units_per_second",
          "elapsed", "overlap", "shortest", "DMIPS")
MIN_TRIALS = 15


def save(path, fields, rows):
    with path.open("w", newline="", encoding="ascii") as f:
        out = csv.writer(f, lineterminator="\n")
        out.writerow(fields)
        out.writerows(rows)


def read(path, fields):
    with path.open(newline="", encoding="ascii") as f:
        reader = csv.reader(f)
        check(tuple(next(reader)) == fields, f"{path.name} header")
        for row in reader:
            check(len(row) == len(fields), f"{path.name} columns")
            yield row


def export(folder, name, values, logs):
    # Caller already checked bitstream, software digests and all trial statuses.
    def log(part):
        return (logs / f"{name}-{part}.log").read_text(errors="replace")

    folder.mkdir(exist_ok=True, parents=True)
    n = values["n"]
    hz = round(values["mhz"] * 1_000_000)
    stamps, trials = [], []

    def add(tick, trial, count, iterations, units, spans, score):
        key = (tick, trial, count, iterations)
        stamps.extend((*key, *s) for s in sorted(spans))
        trials.append((*key, units, *window(spans, count), f"{score:.6f}"))

    # Tick 0 denotes the bare-metal trial. Discard earlier multiplier/FMA spans.
    block = log("verify").split("Dhrystone 2.1 bare")[1]
    add(0, 1, n, 3000000, hz,
        [tuple(int(x, 16) for x in s) for s in HART.findall(block)], values["bare"])
    for tick in (25, 100):
        text = log(f"h{tick}")
        headers = list(HEADER.finditer(text))
        for i, (count, runs, status, _, _, dmips) in enumerate(linux(text)):
            check(status == "PASS", "only validated trials are exportable")
            end = headers[i+1].start() if i+1 < len(headers) else len(text)
            spans = STAMP.findall(text[headers[i].end():end])
            add(tick, i+1, count, runs, 10**9,
                [tuple(map(int, s)) for s in spans], dmips)
    save(folder / "workers.csv", WORKERS, stamps)
    save(folder / "trials.csv", TRIALS, trials)
    return replay(folder)


def replay(folder):
    workers = defaultdict(list)
    for row in read(folder / "workers.csv", WORKERS):
        tick, trial, count, iterations, cpu, start, end = map(int, row)
        check(start >= 0 and end > start, "invalid timestamps")
        workers[tick, trial, count, iterations].append((cpu, start, end))

    runs = defaultdict(list)
    seq = defaultdict(int)
    n = 0
    for row in read(folder / "trials.csv", TRIALS):
        tick, trial, count, iterations, hz, wall, common, shortest = map(int, row[:-1])
        seq[tick] += 1
        check(tick in (0, 25, 100) and trial == seq[tick], "trial number")
        if tick == 0:
            check(trial == 1 and count > 1 and hz > 160000000, "bare-metal clock")
            n = count
        else:
            check(count in (1, n) and hz == 10**9, "Linux nanosecond clock")
        key = tick, trial, count, iterations
        check(key in workers and iterations == 3000000, "trial metadata")
        measured = window(workers.pop(key), count)
        check(measured == (wall, common, shortest) and shortest >= 2*hz, "trial window")
        dmips = count * iterations * hz / wall / 1757
        check(f"{dmips:.6f}" == row[-1], "score differs from timestamps")
        runs[tick, count].append(dmips)
    check(not workers, "unused CPU measurements")
    check(n > 1 and set(runs) == {(0, n), (25, 1), (25, n), (100, 1), (100, n)},
          "missing benchmark group")
    return runs


def accept(runs, tick):
    """Judge the default Linux build on all of its full-machine trials."""
    n, = (count for mode, count in runs if mode == 0)
    check(tick in (25, 100) and (tick, n) in runs, "missing Linux full-machine trials")
    values = runs[tick, n]
    check(len(values) >= MIN_TRIALS, f"need at least {MIN_TRIALS} full-machine Linux trials")
    passed = sum(v >= TARGET_DMIPS for v in values)
    mid = statistics.median(values)
    print(f"Linux {tick} Hz x{n} at or above {TARGET_DMIPS} DMIPS: "
          f"{passed}/{len(values)}, median {mid:.3f} DMIPS")
    check(mid >= TARGET_DMIPS, "full-machine Linux median below target")


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    default = Path(__file__).resolve().parents[1] / "docs/measurements"
    p.add_argument("folder", type=Path, nargs="?", default=default)
    p.add_argument("--accept", type=int, choices=(25, 100), metavar="HZ",
                   help=f"require at least {MIN_TRIALS} full-machine Linux trials and a passing median")
    options = p.parse_args()
    runs = replay(options.folder)
    for (tick, count), items in runs.items():
        mode = f"Linux {tick} Hz" if tick else "bare"
        print(f"{mode} x{count}: {len(items)} trials, min {min(items):.3f} "
              f"median {statistics.median(items):.3f} max {max(items):.3f} DMIPS")
    if options.accept:
        try:
            accept(runs, options.accept)
        except ValueError as exc:
            p.exit(1, f"FAIL: {exc}\n")
