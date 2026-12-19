#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Verify concurrent PL searches against the complete Optdigits answer vector."""
import argparse
import csv
from hashlib import sha256
from pathlib import Path
import re
from statistics import median
import struct

from score import check

Q = 1797
DIGITS = "a88fcce34a8912ee99fb04893ce831c603fcf73799df3c49e93ec05a736beef2"
ANSWERS = "358a8b5ea615a4f5b39a3810be54c058f77aff19da231cf673369a9ccab82a0a"
TEAMS = (1, 4, 8, 13, 26)
FIELDS = "run clients setup_us active_us query client cpu begin_us end_us result".split()


def parse(raw, binary):
    lines = iter(raw.splitlines())

    def match(pattern):
        m = re.fullmatch(pattern, next(lines, ""))
        check(m, f"expected {pattern}")
        return m.groups()

    boot, = match(r"PL clients 6\.6\.76-morecore ([a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})")
    match(r"Cpus_allowed_list:\s+0-25")
    digest = sha256(binary.read_bytes()).hexdigest()
    match(digest+r"  \./interactive")
    match(DIGITS+r"  digits\.dat")
    match(ANSWERS+r"  expected\.dat")
    records = []
    for run, n in enumerate(TEAMS+TEAMS[::-1], 1):
        setup, active = map(int, match(rf"CLIENTS count={n} pin=1 setup_us=(\d+) active_us=(\d+)"))
        for _ in range(Q):
            row = match(r"(\d+) (\d+) (\d+) (\d+) (\d+) (\d+)")
            records.append((run,n,setup,active,*map(int,row)))
        match("CLIENTS PASS checked=1797 correct=1761")
    match("PL clients complete")
    check(next(lines, None) is None, "trailing data")
    return boot, digest, records


def audit(rows):
    rows = iter(rows)
    results = {n: [] for n in TEAMS}
    for run, n in enumerate(TEAMS+TEAMS[::-1], 1):
        first, last = [None]*n, [0]*n
        answers, latency = bytearray(), []
        for q in range(Q):
            row = next(rows, ())
            check(len(row) == len(FIELDS), "incomplete concurrent search")
            trial, workers, setup_us, active_us, query, client, cpu, begin, end, value = row
            if not q:
                setup, active = setup_us, active_us
            check((trial, workers, query, client, cpu) == (run,n,q,q%n,25-q%n),
                  "request routing or order")
            check((setup_us,active_us) == (setup,active) and setup > 0 and
                  last[client] <= begin < end <= active, "invalid monotonic request time")
            if first[client] is None:
                first[client] = begin
            last[client] = end
            check(0 <= value <= 0xffffffff, "invalid result")
            answers.extend(struct.pack("<I",value))
            latency.append(end-begin)
        check(max(first) < min(last), "no common client window")
        check(sha256(answers).hexdigest() == ANSWERS, "incorrect nearest neighbors or distances")
        results[n].append((setup, active, latency))
    check(next(rows, None) is None, "extra concurrent searches")
    for n, group in results.items():
        times = sorted(us for _, _, queries in group for us in queries)
        p95 = times[(95*len(times)-1)//100]
        p99 = times[(99*len(times)-1)//100]
        rate = 2*Q*1e6/sum(t[1] for t in group)
        print(f"clients={n} n={len(times)} setup={median(g[0] for g in group)/1e3:.3f} ms "
              f"median={median(times)/1e3:.3f} p95={p95/1e3:.3f} p99={p99/1e3:.3f} ms "
              f"max={max(times)/1e3:.3f} ms {rate:.2f} queries/s")
    print(f"PASS {2*len(TEAMS)*Q} queries, all distances and indices matched")
    return results


def replay(path):
    with path.open(newline="", encoding="ascii") as src:
        rows = csv.reader(src)
        check(next(rows, []) == FIELDS, "concurrent CSV columns")
        return audit(tuple(map(int, row)) for row in rows)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path, help="raw PL log, or exported CSV when no binary is supplied")
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--csv", type=Path)
    args = parser.parse_args()
    if args.binary:
        boot, digest, records = parse(args.input.read_text(encoding="utf-8-sig"), args.binary)
        audit(records)
        print("interactive SHA256", digest)
        if args.csv:
            with args.csv.open("x", newline="", encoding="ascii") as dst:
                writer = csv.writer(dst, lineterminator="\n")
                writer.writerow(FIELDS)
                writer.writerows(records)
    elif args.csv:
        parser.error("export needs --binary")
    else:
        replay(args.input)
