#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check all PL search measurements, including per-query latency."""
import argparse
from collections import defaultdict
import csv
from hashlib import sha256
from pathlib import Path
from statistics import median
import re


def require(ok, what):
    if not ok:
        raise ValueError(what)


FIELDS = "process kind kernel workers queries round setup_us elapsed_us checked correct process_us".split()


def trials():
    for h in (1, 8, 13, 16, 20, 26, 26, 20, 16, 13, 8, 1):
        for k in ("tile", "query"):
            yield k, h, 1797, 1 if h == 1 else 5
    for h in (1, 8, 13, 16, 20, 26):
        yield "tile", h, 1, 100


def expected_hits(q, i):
    # Digits and expected.dat below, indexed from zero.
    return 1761 if q == 1797 else int(i not in (5, 75, 77, 87))


def audit(raw, binary=None, export=None):
    require(raw.startswith("PL search ") and raw.strip().endswith("PL search complete"),
            "incomplete PL search run")
    hashes = re.findall(r"^([a-f0-9]{64})  (.+)$", raw, re.M)
    require(len(hashes) == 3 and hashes[1:] == [
            ("a88fcce34a8912ee99fb04893ce831c603fcf73799df3c49e93ec05a736beef2", "digits.dat"),
            ("358a8b5ea615a4f5b39a3810be54c058f77aff19da231cf673369a9ccab82a0a", "expected.dat")],
            "missing binary identity or unexpected input data")
    require(not re.search(r"FAIL|mismatch|Traceback|Kernel panic|Oops:|I/O error",raw), "failed search")
    if binary:
        require(hashes[0][0] == sha256(binary.read_bytes()).hexdigest(), "wrong search binary")
    if export:
        require(binary and raw.startswith("PL search 6.6.76-morecore morecore\nMC_PIN=1\n")
                and re.findall(r"^Cpus_allowed_list:\s+(\S+)$", raw, re.M) == ["0-25"]
                and raw.count("\nPL search complete") == 1 and len(raw.splitlines()) == 772,
                "export requires pinned PL run, binary and complete output")
    lines = [s for s in raw.splitlines() if s.startswith(("MODEL ", "SEARCH ", "WALL "))]
    index = 0

    def get(kind):
        nonlocal index
        require(index < len(lines) and lines[index].startswith(kind+" "), "missing "+kind)
        words = lines[index].split()[1:]
        index += 1
        d = dict(x.split("=", 1) for x in words)
        require(len(words) == len(d), "duplicate argument")
        return d

    results = defaultdict(list)
    observations = []
    for proc, (k, h, q, n) in enumerate(trials(), 1):
        group = "all" if q == 1797 else "single"
        spec = get("MODEL")
        setup = int(spec["setup_us"])
        require(spec["kernel"] == k and int(spec["workers"]) == h and setup > 0, "model identity")
        samples = []
        for i in range(n):
            row = get("SEARCH")
            us = int(row["elapsed_us"])
            require(row["kernel"] == k and int(row["workers"]) == h and int(row["round"]) == i
                    and int(row["start"]) == (0 if q == 1797 else i) and us > 0,
                    "search identity or elapsed time")
            require(int(row["q"]) == int(row["checked"]) == q and
                    int(row["correct"]) == expected_hits(q,i),
                    "search verification failed")
            samples.append(us)
        wall = get("WALL")
        total = int(wall["elapsed_us"])
        require(wall["tag"] == f"{group}-{k}-{h}" and wall["status"] == "0"
                and total >= setup+sum(samples), "wall measurement")
        results[group, k, h].append((setup, samples, total))
        observations.extend((proc, group, k, h, q, i, setup, us, q, expected_hits(q,i), total)
                            for i, us in enumerate(samples))
    require(index == len(lines), "extra measurements")
    if export:
        with export.open("x", newline="", encoding="ascii") as out:
            writer = csv.writer(out, lineterminator="\n")
            writer.writerow(FIELDS)
            writer.writerows(observations)
    return results


def replay(path):
    results = defaultdict(list)
    with path.open(newline="", encoding="ascii") as src:
        rows = csv.reader(src)
        require(next(rows, []) == FIELDS, "search CSV header")
        for proc, (k, h, q, n) in enumerate(trials(), 1):
            group = "all" if q == 1797 else "single"
            samples = []
            for i in range(n):
                row = next(rows, [])
                require(len(row) == len(FIELDS) and row[:6] ==
                        [str(proc),group,k,str(h),str(q),str(i)], "search CSV order")
                begin, us, checked, correct, wall = map(int,row[6:])
                if not i:
                    setup, total = begin, wall
                require((begin,wall) == (setup,total) and min(us,setup)>0 and
                        checked==q and correct==expected_hits(q,i), "invalid search sample")
                samples.append(us)
            require(total >= setup+sum(samples), "inconsistent process time")
            results[group,k,h].append((setup,samples,total))
        require(next(rows, None) is None, "extra search results")
    return results


def report(results):
    for key, runs in results.items():
        times = sorted(s for _, samples, _ in runs for s in samples)
        wall = median(total for _, _, total in runs)
        setup = median(v for v, _, _ in runs)
        print(*key, f"rounds={len(times)} setup={setup/1e3:.3f} median={median(times)/1e3:.3f} "
              f"p95={times[(len(times)*95-1)//100]/1e3:.3f} max={max(times)/1e3:.3f} "
              f"process={wall/1e3:.3f} ms")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("log", type=Path)
    cli.add_argument("--binary", type=Path)
    cli.add_argument("--csv", type=Path)
    cli.add_argument("--replay-csv", action="store_true")
    args = cli.parse_args()
    if args.replay_csv:
        if args.binary or args.csv:
            cli.error("CSV replay does not need raw input or an export path")
        report(replay(args.log))
    else:
        report(audit(args.log.read_text(encoding="utf-8-sig"), args.binary, args.csv))
