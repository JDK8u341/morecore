#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check ARM service-state samples and guest timings from board/scale.py."""
import argparse
import csv
from collections import defaultdict
from pathlib import Path
import re
from statistics import median
from score import check, linux

SAMPLES = re.compile(r"^Workers (\d+) Samples=(\d+) busy=(\d+) user_pc=(\d+) cycles=(\d+) L2miss=(\d+)", re.M)


def histogram(text, name):
    result = re.findall(r"^" + name + r"((?: \d+=\d+)*)\s*$", text, re.M)
    check(len(result) == 1, "missing or duplicate " + name)
    pairs = re.findall(r"(\d+)=(\d+)", result[0])
    counts = {int(k): int(v) for k, v in pairs}
    check(len(counts) == len(pairs), "repeated histogram key")
    return counts


def rows(text):
    header = re.search(r"^PL ([a-f0-9]{64}) (\d+)$", text, re.M)
    clock = re.search(r"clock=([0-9.]+) MHz", text)
    check(header and clock and float(clock[1]) > 160, "missing board or clock")
    cores = int(header[2])
    trials = list(SAMPLES.finditer(text))
    check(1 <= cores <= 32 and trials and len(trials) == len(list(linux(text))), "trial count")
    for i, m in enumerate(trials):
        section = text[m.end():trials[i+1].start() if i+1 < len(trials) else len(text)]
        n, samples, busy, user, cycles, misses = map(int, m.groups())
        state = histogram(section, "state")
        requests = histogram(section, "request")
        harts = histogram(section, "hart")
        check(0 <= user <= busy <= samples and samples > 0, "sample range")
        check(sum(state.values()) == samples and samples - state.get(5, 0) == busy, "busy count")
        check(sum(harts.values()) == sum(requests.values()) == busy, "request and owner totals")
        check(all(0 <= h < cores for h in harts), "invalid hart")
        check(1 <= n <= cores and 0 <= misses <= cycles and cycles > 0, "invalid sample window")
        [(workers, iterations, status, wall, common, score)] = list(linux(section))
        arm = re.search(r"^ARM monotonic ([\d.]+) s", section, re.M)
        check(n == workers and status == "PASS" and iterations == 3000000, "workload mismatch")
        check(arm and float(arm[1])*1.01 >= wall and float(arm[1]) >= cycles/(float(clock[1])*1e6),
              "ARM elapsed time")
        yield dict(trial=i+1, workers=n, cpus=cores, DMIPS=round(score, 6), samples=samples,
                   busy=busy, refill=state.get(10, 0), wait_div=state.get(12, 0),
                   sample_cycles=cycles, l2_misses=misses, wall_s=wall, overlap_s=common)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("log", type=Path)
    p.add_argument("--csv", type=Path)
    args = p.parse_args()
    data = list(rows(args.log.read_text(errors="replace")))
    if args.csv:
        with args.csv.open("w", newline="") as f:
            output = csv.DictWriter(f, fieldnames=list(data[0]), lineterminator="\n")
            output.writeheader()
            output.writerows(data)
    groups = defaultdict(list)
    for row in data:
        groups[row["workers"]].append(row)
    print("workers  runs    DMIPS  per worker  busy %  refill %  wait_div %  L2 misses/Mcycle")
    for n, group in sorted(groups.items()):
        score = median(v["DMIPS"] for v in group)
        shares = [median(100*v[k]/v["samples"] for v in group) for k in ("busy", "refill", "wait_div")]
        miss = median(1e6*v["l2_misses"]/v["sample_cycles"] for v in group)
        print(f"{n:7} {len(group):5} {score:8.1f} {score/n:11.1f} {shares[0]:7.1f}"
              f" {shares[1]:9.1f} {shares[2]:11.1f} {miss:18.1f}")


if __name__ == "__main__":
    main()
