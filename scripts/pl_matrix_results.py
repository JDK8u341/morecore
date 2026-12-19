#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Audit all paired runs of examples/pl-matrix.sh and report wall times."""
from pathlib import Path
from hashlib import sha256
from statistics import median
import argparse
import csv
import re


def identity(text):
    """Fields which must match between the one-shot and repeated tests."""
    result = []
    for field in (r"PL matrix (\S+ \S+)", r"PLAN calls=[14] boot=(\S+)", r"Cpus_allowed_list:\s+(\S+)",
                  r"SPREAD=([NY])", r"TIMEBASE=([a-f0-9]{8})", r"([0-9a-f]{64})  \S+",
                  r"(.*\bconsole=\S+.*)", r"MemTotal:\s+(\d+) kB"):
        values = re.findall("^" + field + "$", text, re.M)
        if len(values) != 1:
            raise ValueError(f"missing or ambiguous system or binary identity for {field}")
        result.append(values[0])
    return result


def compare(text, accept=False, once=False, samples=None):
    rows = {}
    checked = 0
    repeats = 1 if once else 4
    plans = [s for s in text.splitlines() if s.startswith("PLAN ")]
    if once or plans:
        if (len(plans) != 1 or not re.fullmatch(
                rf"PLAN calls={repeats} boot=[a-f0-9]{{8}}(?:-[a-f0-9]{{4}}){{3}}-[a-f0-9]{{12}}", plans[0])
                or not re.search(r"^Cpus_allowed_list:\s+0-25$", text, re.M)):
            raise ValueError("wrong matrix mode, CPU set or boot ID")
    if (text.count("PL GEMM scalar reference PASS") != 1 or
            re.search(r"\b(?:FAIL|mismatch|Kernel panic|Oops)\b", text) or
            not text.rstrip().endswith("PL matrix complete") or text.count("PL matrix complete") != 1 or
            len(re.findall(r"^[0-9a-f]{64}  \S+$", text, re.M)) != 1):
        raise ValueError("missing test confirmation or executable identity")
    refs = [(1,1,1,1), (2,17,3,4), (31,16,29,2), (7,33,99,3), (64,64,64,4), (33,15,65,7),
            (127,32,17,6), (97,3,129,9), (129,97,79,13), (161,39,193,26), (13,2048,9,2), (2048,1,2,4)]
    pre = text.split("PL GEMM scalar reference PASS", 1)[0]
    tests = [s for s in pre.splitlines() if s.startswith("GEMM ")]
    if len(tests) != len(refs) or re.search(r"^round=", pre, re.M):
        raise ValueError("incomplete scalar checks or unexpected trials")
    for (m, k, n, h), line in zip(refs, tests):
        spec = f"GEMM PASS m={m} k={k} n={n} workers={h} checked={m*n*3} "
        if not re.fullmatch(spec + r"setup_us=\d+ close_us=\d+ call_us=\d+,\d+,\d+", line):
            raise ValueError("scalar case does not match expected dimensions")
    pending = None
    order = []
    for line in text.split("PL GEMM scalar reference PASS", 1)[1].strip().splitlines()[:-1]:
        if line.startswith("round="):
            m = re.fullmatch(r"round=(\d+) n=(\d+) h=(\d+)", line)
            if not m or pending:
                raise ValueError(line)
            pending = tuple(map(int, m.groups()))
        elif line.startswith("GEMM PASS") and pending:
            fields = [item.split("=", 1) for item in line.split()[2:]]
            d = dict(fields)
            if (len(fields) != len(d) or
                    set(d) != set("m k n workers checked setup_us close_us call_us".split())):
                raise ValueError("invalid output fields")
            trial, n, h = pending
            calls = list(map(int, d["call_us"].split(",")))
            if (pending in rows or len(calls) != repeats or min(calls) <= 0 or
                    any(int(d[x]) != n for x in ("m", "k", "n")) or int(d["workers"]) != h or
                    int(d["checked"]) != n*n*repeats):
                raise ValueError(line)
            setup, close = int(d["setup_us"]), int(d["close_us"])
            if min(setup, close) <= 0:
                raise ValueError("invalid setup or teardown time")
            if samples is not None:
                samples.append((repeats, trial, n, h, setup, *calls, *[""]*(4-repeats), close, int(d["checked"])))
            total = setup+calls[0]+close
            rows[pending] = ((total, calls[0], setup, close) if once else
                             (total, (setup + sum(calls) + close)/4, median(calls[1:]), setup, close))
            checked += n*n*repeats
            order.append(pending)
            pending = None
        else:
            raise ValueError(f"unexpected matrix record {line!r}")
    expected = [(i, n, h) for n in (104, 416, 512) for i in range(1, 7)
                for h in ((13, 26) if i % 2 else (26, 13))]
    if order != expected or pending:
        raise ValueError("incorrect pair order or missing trial")
    slow = []
    for n in (104, 416, 512):
        out = {}
        for h in (13, 26):
            data = [rows[i, n, h] for i in range(1, 7)]
            out[h] = [median(col)/1000 for col in zip(*data)]
            if once:
                print(f"{n} x{h} one-shot={out[h][0]:.3f} first={out[h][1]:.3f} "
                      f"open={out[h][2]:.3f} close={out[h][3]:.3f} ms")
            else:
                print(f"{n} x{h} first+open+close={out[h][0]:.3f} four-call-mean={out[h][1]:.3f} "
                      f"reused={out[h][2]:.3f} open={out[h][3]:.3f} close={out[h][4]:.3f} ms")
        labels = ("one-shot", "first") if once else ("first", "four-call-mean", "reused")
        wins = sum(rows[i, n, 26][0] < rows[i, n, 13][0] for i in range(1, 7))
        print(f"{n} 26 vs 13 elapsed reduction: " + ", ".join(
            f"{label}={100*(1-out[26][idx]/out[13][idx]):.1f}%"
            for idx, label in enumerate(labels)) + f" (first wins {wins}/6)")
        if n in (416, 512) and out[26][0] >= out[13][0]:
            slow.append(n)
    print(f"Audited {len(rows)} sessions and {checked} PL outputs")
    if accept and slow:
        raise ValueError(f"26-worker first call including setup and teardown did not beat 13 for {slow}")
    return rows


def paired(one, many, binary, *, accept=False, export=None):
    meta = identity(one)
    if meta != identity(many) or sha256(binary.read_bytes()).hexdigest() != meta[5]:
        raise ValueError("one-shot/reuse system or executable mismatch")
    data = []
    compare(one, accept=accept, once=True, samples=data)
    compare(many, accept=accept, samples=data)
    if export:
        with export.open("x", newline="", encoding="ascii") as output:
            writer = csv.writer(output, lineterminator="\n")
            writer.writerow(("calls", "round", "n", "workers", "setup_us", "call1_us", "call2_us",
                             "call3_us", "call4_us", "close_us", "checked", "timebase_hz",
                             "mc_spread", "mem_total_kib", "executable_sha256"))
            writer.writerows((*row, int(meta[4], 16), meta[3], meta[7], meta[5]) for row in data)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    parser.add_argument("--accept", action="store_true", help="also check 26 vs 13 complete first call")
    parser.add_argument("--once", action="store_true", help="expect a separate one-shot process per trial")
    parser.add_argument("--paired", nargs=2, type=Path, metavar=("REUSE_LOG", "BINARY"),
                        help="check a one-shot log against a reuse log and the executable")
    parser.add_argument("--csv", type=Path, help="export all audited timings with --paired")
    args = parser.parse_args()
    text = args.log.read_text(encoding="utf-8-sig")
    if args.paired:
        reuse, binary = args.paired
        paired(text, reuse.read_text(encoding="utf-8-sig"), binary, accept=args.accept, export=args.csv)
    elif args.csv:
        parser.error("--csv requires --paired")
    else:
        compare(text, accept=args.accept, once=args.once)
