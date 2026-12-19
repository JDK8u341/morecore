#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Time ordinary anonymous page faults with the same worker and memory placement."""
import argparse
import csv
import math
import os
from pathlib import Path
import re
import statistics
import sys

META = "bitstream_sha256 pll_hz linux normal_MiB pool_MiB".split()
FIELDS = META + ("trial mib threads tier policy pages reused clears first_fill_s "
                 "read_check_s write_fault_s zero_check_s").split()


def require(ok, msg):
    if not ok:
        raise ValueError(msg)


def schedule(repeat, mib):
    for trial in range(1, repeat+1):
        for threads in (1, 8):
            for tier in ("local", "external"):
                for mode in (("auto", "software") if trial % 2 else ("software", "auto")):
                    yield trial, mib, threads, tier, mode


def validate(row):
    pages = int(row["mib"]) * 256
    require(int(row["pages"]) == pages and 0 <= int(row["reused"]) <= pages,
            "Bad page totals")
    clears = int(row["clears"])
    # Some additional faults are due to the shell and the worker stacks.
    require((clears == 0 if row["policy"] == "software" else clears >= 2*pages),
            "Expected automatic hardware clearing and a software-only control")
    for key in FIELDS[-4:]:
        seconds = float(row[key])
        require(math.isfinite(seconds) and seconds > 0, "Invalid elapsed time")


def parse(data, trial, mib, threads, tier, policy):
    pages = mib * 256
    pl, ps = (mib*1024, 0) if tier == "local" else (0, mib*1024)
    where = f"PL={pl} KiB PS={ps} KiB"
    require(f"ordinary allocation {mib} MiB, {threads} workers," in data and
            f"resident {where}" in data and
            f"MC memory PASS {mib} MiB {pages*1024} verified words" in data,
            "Incomplete verification or mixed memory placement")
    reuse = re.search(rf"MC zero PASS {pages} pages reused=(\d+) {where}", data)
    counter = re.search(r"MC cleared (\d+) (\d+)", data)
    require(reuse and counter, "Missing page counters")
    row = dict(trial=trial, mib=mib, threads=threads, tier=tier, policy=policy,
               pages=pages, reused=int(reuse[1]), clears=int(counter[2])-int(counter[1]))
    for label, key in zip(("first touch + fill", tier+" read + check",
                           "one write fault per page", "anonymous zero check"), FIELDS[-4:]):
        elapsed = re.search(re.escape(label)+rf" {pages} pages (\d+\.\d+) s ", data)
        require(elapsed, "Missing " + label)
        row[key] = elapsed[1]
    validate(row)
    return row


def command(mib, threads, tier, policy):
    mode = "stream-zero" if tier == "external" else "zero"
    force = "N" if policy == "auto" else "Y"
    # A console timeout does not abort the command. Restore from inside
    # the same shell on success or error, including a lost PS connection.
    return ("set -e; cd /sys/module/mc_platform/parameters; "
            "old=$(cat software_zero); trap 'echo \"$old\" > software_zero' EXIT; "
            f"echo {force} > software_zero; before=$(cat cleared_pages); "
            f"mcmem {mib} {threads} {mode}; echo MC cleared \"$before\" $(cat cleared_pages)")


def measure(repeat, mib):
    from morecore import MoreCore
    base = Path(__file__).resolve().parent
    require(os.geteuid() == 0 and
            Path("/run/morecore-platform/owner").read_text().strip() == str(base),
            "Use the PYNQ interpreter in the running release")
    mc = MoreCore(base)
    stats = mc.memory()
    require(mc.n >= 8 and stats["ram_mib"] >= 2*mib, "Need eight cores and PS memory")
    mc.run("dmesg | grep -F 'anonymous page clear self-test passed'")
    meta = dict(bitstream_sha256=mc.info["bitstream_sha256"], pll_hz=mc.info["pll_hz"],
                linux=mc.run("uname -r").strip(), normal_MiB=stats["ram_mib"], pool_MiB=stats["pool_mib"])
    writer = csv.DictWriter(sys.stdout, fieldnames=FIELDS, lineterminator="\n")
    writer.writeheader()
    for spec in schedule(repeat, mib):
        data = mc.run(command(*spec[1:]), timeout=240)
        writer.writerow(dict(meta, **parse(data, *spec)))
        sys.stdout.flush()


def summarize(path):
    with path.open(newline="") as f:
        reader = csv.DictReader(f)
        require(reader.fieldnames == FIELDS, "Unexpected columns")
        rows = list(reader)
    repeat, extra = divmod(len(rows), 8)
    require(not extra and repeat >= 2 and repeat % 2 == 0, "Missing alternating pairs")
    ident = [rows[0][k] for k in META]
    require(re.fullmatch("[a-f0-9]{64}", ident[0]) and int(ident[1]) > 0, "Invalid platform")
    mib = int(rows[0]["mib"])
    groups = {}
    for spec, row in zip(schedule(repeat, mib), rows):
        require([row[k] for k in META] == ident, "Platform changed")
        require((int(row["trial"]), int(row["mib"]), int(row["threads"]),
                 row["tier"], row["policy"]) == spec, "Wrong capture order")
        validate(row)
        groups.setdefault(spec[2:], []).append(row)
    print(path.name, *ident[1:], f"{mib} MiB, {repeat} trials per case")
    print("threads tier policy first_fill_MiBs read_check_MiBs fault_us_per_page zero_check_MiBs")
    for key, samples in sorted(groups.items()):
        med = [statistics.median(float(r[k]) for r in samples) for k in FIELDS[-4:]]
        print(*key, *(f"{metric:.2f}" for metric in
                     (mib/med[0], mib/med[1], med[2]*1e6/(mib*256), mib/med[3])))


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--measure", action="store_true", help="temporarily toggle PL software_zero on an idle board")
    cli.add_argument("--repeat", type=int, default=4, choices=range(2, 33, 2))
    cli.add_argument("--mib", type=int, default=32, choices=(8, 16, 32, 64))
    cli.add_argument("capture", nargs="?", type=Path)
    args = cli.parse_args()
    if args.measure and not args.capture:
        measure(args.repeat, args.mib)
    elif args.capture and not args.measure:
        summarize(args.capture)
    else:
        cli.error("choose --measure or supply one CSV file")
