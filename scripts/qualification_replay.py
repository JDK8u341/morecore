#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Recalculate the public hp26yz2 tables. This never accesses the live board."""
import argparse
from collections import defaultdict
import csv
from pathlib import Path
import re
from statistics import median

from dhry_results import audit as dhry_audit, NAMES
from platform_evidence import replay as dmips
from pl_stress_results import replay_times
from score import check


def records(path, fields):
    with path.open(newline="", encoding="ascii") as src:
        reader = csv.DictReader(src)
        check(reader.fieldnames == fields.split(), f"columns in {path.name}")
        for row in reader:
            check(None not in row and None not in row.values(), f"columns in {path.name}")
            yield row


def native(path, bit, *, accept=False):
    marks, times = set(), []
    for row in records(path, "round jobs profile full_us edit_us noop_us total_kib filesystem "
                       "capacity_kib spread bitstream_sha256 gcc_sha256 cc1_sha256 as_sha256 "
                       "ld_sha256 make_sha256"):
        check(int(row["round"]) == len(times)+1 and row["bitstream_sha256"] == bit, "build identity")
        for key in ("gcc", "cc1", "as", "ld", "make"):
            check(re.fullmatch("[0-9a-f]{64}", row[key+"_sha256"]), "compiler digest")
        sample = tuple(int(row[x+"_us"]) for x in ("full", "edit", "noop"))
        check(min(sample) > 0 and sample not in times, "nonpositive or repeated build sample")
        times.append(sample)
        marks.add(tuple(row[k] for k in row if k != "round" and not k.endswith("_us")))
    check(len(marks) == 1 and len(times) >= 3, "missing or mixed builds")
    mark, = marks
    full, edit, noop = (median(values)/1e6 for values in zip(*times))
    if accept:
        check(full <= 1800 and edit <= 60, "PL native build thresholds")
    print(f"PL native -j{mark[0]} {mark[1]} n={len(times)} full={full:.3f}s "
          f"edit={edit:.3f}s unchanged={noop:.3f}s")
    return mark[2], mark[5]


def matrix(path, hz, memory, spread, auto=False, *, accept=False):
    fields = ("calls n round mode workers" if auto else "calls round n workers")
    fields += " setup_us call1_us call2_us call3_us call4_us close_us checked "
    if not auto:
        fields += "timebase_hz mc_spread mem_total_kib "
    order, digests = [], set()
    sizes = (64, 104, 160, 208, 256, 320, 384, 416, 512) if auto else (104, 416, 512)
    modes = ("auto", "26") if auto else ("13", "26")
    datasets = defaultdict(list)
    first = defaultdict(list)
    choices = defaultdict(set)
    checked = 0
    for row in records(path, fields + "executable_sha256"):
        calls, n, trial, h = (int(row[k]) for k in ("calls", "n", "round", "workers"))
        mode = row.get("mode", row["workers"])
        check(calls in (1, 4) and n in sizes and mode in modes and 1 <= h <= 26 and
              (mode == "auto" or int(mode) == h), "team or workload")
        check(int(row["checked"]) == calls*n*n, "wrong validation count")
        if not auto:
            check((row["timebase_hz"], row["mem_total_kib"], row["mc_spread"]) ==
                  (hz, memory, spread), "matrix system configuration")
        digest = row["executable_sha256"]
        check(re.fullmatch("[0-9a-f]{64}", digest), "matrix digest")
        digests.add(digest)
        order.append((calls, n, trial, mode))
        checked += calls*n*n
        times = [row[f"call{i}_us"] for i in range(1, 5)]
        check(not any(times[calls:]), "too many calls")
        cpu = [int(x) for x in times[:calls]]
        setup, close = int(row["setup_us"]), int(row["close_us"])
        check(min(setup, close, *cpu) > 0, "nonpositive timing")
        key = calls, n, mode
        choices[key].add(h)
        datasets[key].append((setup+sum(cpu)+close)/calls)
        first[key].append(setup+cpu[0]+close)
    expected = [(calls, n, i, mode) for calls in (1, 4) for n in sizes
                for i in range(1, 5 if auto else 7) for mode in (modes if i % 2 else modes[::-1])]
    check(order == expected and len(digests) == 1, "missing, reordered or mixed matrix trials")
    check(all(len(x) == 1 for x in choices.values()), "inconsistent team")
    print(f"{path.name} {len(order)} programs, {checked} checked outputs, setup and teardown included")
    for count in (1, 4):
        for n in sizes:
            left, right = (median(datasets[count, n, name])/1000 for name in modes)
            team, = choices[count, n, modes[0]]
            label = f"auto ({team})" if auto else "13"
            print(f"  {count} x {n}: {label} {left:.3f} ms vs 26 {right:.3f} ms per product")
            if accept and not auto and n in (416, 512):
                check(median(first[count, n, "26"]) < median(first[count, n, "13"]),
                      f"26-worker first call did not beat 13 at {n}, calls={count}")
    return digests.pop()


def replay(folder):
    board = folder/"hp26yz2"
    _, bit, _ = replay_times(folder/"hp26yz2-short.csv")
    memory, spread = native(folder/"hp26yz2-native.csv", bit)
    dmips(board)
    dhry_audit(board/"dhrystone")
    clocks = set()
    for item in (board, *(board/"dhrystone"/n for n in NAMES)):
        with (item/"os-trials.csv").open(newline="", encoding="ascii") as src:
            for row in csv.DictReader(src):
                check(row["bitstream_sha256"] == bit and row["cpus"] == "26", "mixed platforms")
                clocks.add(row["nominal_hz"])
    hz, = clocks
    original = matrix(board/"gemm.csv", hz, memory, spread)
    updated = matrix(board/"gemm-auto-build.csv", hz, memory, spread)
    check(updated != original and updated == matrix(board/"gemm-auto.csv", hz, memory, spread, True),
          "mixed matrix executables")
    print("PASS offline timing replay. Raw logs are required for board qualification.")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--folder", type=Path, default=Path(__file__).resolve().parents[1]/"docs/measurements")
    replay(cli.parse_args().folder)
