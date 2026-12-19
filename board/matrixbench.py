#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Compare the actual 13- and 26-hart kernels, including team setup and teardown."""
import argparse
import csv
from math import isfinite
import os
from pathlib import Path
import re
import statistics
import subprocess
import sys
import time

SIZES = (104, 208, 256, 416, 512)
# Each matrix has independent inputs. Keep the largest batch within
# the 31 MiB usable part of a standard 32 MiB shared window.
BATCHES = {4: 4096, 28: 260, 64: 24, 104: 12, 128: 12, 164: 5, 208: 6,
           256: 4, 416: 3, 512: 2}
TEAMS = (("sleep", 13), ("team", 13), ("sleep", 26), ("team", 26))
META = "bitstream_sha256 pll_hz linux normal_MiB pool_MiB".split()
TIMES = "compute_ms release_ms dispatch_ms with_pack_ms".split()
FIELDS = META + "trial n mode harts checked open_ms close_ms unpack_ms total_ms arm_reference_ms".split()
FIELDS += [f"{key}_{i}" for i in (1, 2) for key in TIMES]
LEGACY = FIELDS
FIELDS = FIELDS + ["backend"]


def require(valid, message):
    if not valid:
        raise ValueError(message)


def schedule(repeat, batch=False):
    # Reverse every adjacent pair to avoid favoring either launch order.
    for trial in range(1, repeat+1):
        teams = TEAMS[1::2] if batch else TEAMS
        for size in BATCHES if batch else SIZES:
            for mode, harts in teams if trial % 2 else reversed(teams):
                yield trial, size, mode, harts


def plan(repeat, experiment, native):
    """Return (spec, expected backend, extra CSV values, pause before launch)."""
    if experiment in ("standard", "batch"):
        for spec in schedule(repeat, experiment == "batch"):
            extra = {"jobs": BATCHES[spec[1]]} if experiment == "batch" else {}
            # Isolate small single-pair submissions from previous polls.
            yield spec, native, extra, not extra and spec[1] == 104
        return
    for trial in range(1, repeat+1):
        teams = (13, 26) if trial % 2 else (26, 13)
        if experiment == "compare":
            require(native == "dot16", "Comparison requires DOT16 hardware and worker")
            paths = ("rv32m", "dot16") if trial % 2 else ("dot16", "rv32m")
            for n in SIZES:
                for h in teams:
                    for path in paths:
                        yield (trial, n, "team", h), path, {"comparison": "same-board"}, True
        elif experiment == "burst":
            for n in (64, 104):
                for h in teams:
                    for seq in range(1, 9):
                        yield (trial, n, "team", h), native, {"sequence": seq}, seq == 1
        else:
            raise ValueError("Unknown test")


def check(row):
    def ms(key):
        value = float(row[key])
        require(isfinite(value) and value > 0, f"Invalid time {key}")
        return value

    jobs = int(row.get("jobs", 1))
    require(1 <= jobs <= 4096 and int(row["n"])**2 * jobs == int(row["checked"]),
            "Incomplete result")
    ms("arm_reference_ms")
    total = ms("open_ms") + ms("close_ms") + ms("unpack_ms")
    for i in (1, 2):
        calc, release, dispatch, packed = (ms(f"{k}_{i}") for k in TIMES)
        require(packed >= dispatch >= calc+release-0.01, "Inconsistent dispatch time")
        total += packed
    require(abs(total-ms("total_ms")) < 0.005, "Inconsistent session time")


def invoke(exe, trial, n, mode, harts, jobs=1):
    out = subprocess.check_output([str(exe), str(n), str(harts), mode, str(jobs)],
                                  text=True, timeout=120)
    return parse(out, trial, n, mode, harts, jobs)


def parse(out, trial, n, mode, harts, jobs=1):
    lines = out.splitlines()
    if jobs > 1:
        require(len(lines) == 4 and lines[2].startswith("BATCH PASS "), "Missing batch")
        detail = dict(x.split("=") for x in lines.pop(2).split()[2:])
        require(int(detail["jobs"]) == jobs, "Wrong batch count")
    require(len(lines) == 3 and lines[2].startswith("SESSION PASS "), "Incomplete session")
    row = dict(x.split("=") for x in lines[2].split()[2:])
    require(row["mode"] == mode, "Unexpected policy")
    require(row.setdefault("backend", "rv32m") in ("rv32m", "dot16"), "Unknown matrix kernel")
    row.update(trial=trial, n=n, harts=harts)
    if jobs > 1:
        row["jobs"] = jobs
        require(abs(float(detail["ms_per_matrix"])*2*jobs - float(row["total_ms"])) < 0.006,
                "Inconsistent batch time")
    for i, line in enumerate(lines[:2], 1):
        require(line.startswith("MATMUL PASS "), "ARM comparison missing")
        values = dict(x.split("=") for x in line.split()[2:])
        require([int(values[k]) for k in ("n", "harts", "pass", "checked")] ==
                [n, harts, i, n*n*jobs], "Wrong matrix, team or pass")
        row["checked"] = values["checked"]
        row["arm_reference_ms"] = values["arm_reference_ms"]
        for key in TIMES:
            row[f"{key}_{i}"] = values[key]
    check(row)
    return row


def measure(repeat, experiment="standard"):
    from morecore import MoreCore
    base = Path(__file__).resolve().parent
    require(os.geteuid() == 0 and
            Path("/run/morecore-platform/owner").read_text().strip() == str(base),
            "Use the privileged PYNQ interpreter in the running release")
    mc = MoreCore(base)
    mc._ready()
    require(mc.n == 26 and mc.info["worker"] == "sw/mc_matmul.c", "Expected 26-core matrix release")
    params = Path("/sys/module/mcps/parameters")
    meta = dict(bitstream_sha256=mc.info["bitstream_sha256"], pll_hz=mc.info["pll_hz"],
                linux=mc.run("uname -r").strip(),
                normal_MiB=(params/"ram_mib").read_text().strip(),
                pool_MiB=(params/"mib").read_text().strip())
    backend = "dot16" if mc.memory()["features"] & 256 else "rv32m"
    tests = list(plan(repeat, experiment, backend))
    columns = FIELDS + list(tests[0][2])
    writer = csv.DictWriter(sys.stdout, fieldnames=columns, lineterminator="\n")
    writer.writeheader()
    for spec, path, extra, pause in tests:
        if pause:
            time.sleep(0.08)
        exe = "mcmatrix-rv32m" if path != backend else "mcmatrix"
        row = invoke(base/"board/platform"/exe, *spec, jobs=extra.get("jobs", 1))
        require(row["backend"] == path, "Matrix worker did not negotiate expected kernel")
        row.update(extra)
        writer.writerow(dict(meta, **row))
        sys.stdout.flush()


def summarize(path):
    with path.open(newline="") as f:
        reader = csv.DictReader(f)
        formats = {"batch": ["jobs"], "compare": ["comparison"], "burst": ["sequence"]}
        experiment = next((k for k, v in formats.items() if reader.fieldnames == FIELDS+v), "standard")
        require(experiment != "standard" or reader.fieldnames in (FIELDS, LEGACY), "Unexpected columns")
        rows = list(reader)
    repeat, extra = divmod(len(rows), len(list(plan(1, experiment, "dot16"))))
    require(not extra and repeat >= 2 and repeat % 2 == 0, "Missing alternating pairs")
    ident = [rows[0][k] for k in META]
    require(re.fullmatch("[a-f0-9]{64}", ident[0]) and int(ident[1]) > 0, "Invalid platform")
    backend = rows[0].get("backend", "rv32m")
    require(backend in ("rv32m", "dot16"), "Unknown backend")
    if experiment == "compare":
        backend = "dot16"
    groups = {}
    for (spec, expected, fields, _), row in zip(plan(repeat, experiment, backend), rows):
        require(None not in row and all(row[k] == str(v) for k, v in fields.items()), "Changed test")
        require([row[k] for k in META] == ident, "Platform changed")
        require(row.get("backend", "rv32m") == expected, "Kernel changed")
        require((int(row["trial"]), int(row["n"]), row["mode"], int(row["harts"])) == spec,
                "Wrong capture order or missing sample")
        check(row)
        label = spec[2]
        if experiment == "burst":
            label = "first" if fields["sequence"] == 1 else "subsequent"
        if experiment == "compare":
            label = expected
        groups.setdefault((spec[1], label, spec[3]), []).append(row)
    print(path.name, *ident[1:], backend, experiment, f"rounds={repeat}")
    print("N mode harts jobs compute_ms with_pack_ms session_ms_per_matrix")
    for key, samples in sorted(groups.items()):
        med = [statistics.median(float(s[f"{metric}_{i}"]) for s in samples for i in (1, 2))
               for metric in ("compute_ms", "with_pack_ms")]
        med.append(statistics.median(float(s["total_ms"])/2 for s in samples))
        jobs = BATCHES[key[0]] if experiment == 'batch' else 1
        print(*key, jobs, *(f"{m/jobs:.4f}" for m in med))


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--measure", action="store_true", help="write CSV to stdout on PYNQ")
    kind = cli.add_mutually_exclusive_group()
    kind.add_argument("--batch", dest="experiment", action="store_const", const="batch",
                      help="measure independent matrix batches")
    kind.add_argument("--burst", dest="experiment", action="store_const", const="burst",
                      help="compare first and subsequent sessions in groups of eight")
    kind.add_argument("--compare", dest="experiment", action="store_const", const="compare",
                      help="alternate RV32M and DOT16 on one bitstream")
    cli.add_argument("--repeat", type=int, default=6, choices=range(2, 33, 2))
    cli.add_argument("capture", nargs="?", type=Path, help="verify and summarize a CSV offline")
    args = cli.parse_args()
    if args.measure and not args.capture:
        measure(args.repeat, args.experiment or "standard")
    elif args.capture and not args.measure and not args.experiment:
        summarize(args.capture)
    else:
        cli.error("choose --measure or supply one CSV file")
