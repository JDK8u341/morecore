#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Audit the AC880 Pro reference results, including the identity across tests."""
import argparse
import csv
import hashlib
import json
from pathlib import Path
import statistics
import sys

from evidence import read
from platform_evidence import replay
from platform_results import audit, FILES
from score import check

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "board"))
import ipcbench
import matrixbench
import pagebench


def records(path):
    with path.open(newline="", encoding="utf-8-sig") as file:
        reader = csv.DictReader(file)
        rows = list(reader)
        check(rows and all(None not in r and None not in r.values() for r in rows),
              f"Empty or incomplete file {path}")
        return rows


def verify(folder, runtime=None):
    replay(folder)
    audit({k: list(read(folder / f"os-{k}.csv", v)) for k, v in FILES.items()})
    trials = records(folder / "os-trials.csv")
    check(len(trials) == 15 and all(row["cpus"] == "26" for row in trials),
          "Expected 15 trials on all 26 harts")
    ref = trials[0]
    identity = (ref["bitstream_sha256"], ref["nominal_hz"], "6.6.76-morecore", "512", "32")
    if runtime:
        meta = json.loads((runtime / "implementation.json").read_text())
        bit = hashlib.sha256((runtime / "morecore.bit").read_bytes()).hexdigest()
        check(meta["passed"] and meta["harts"] == 26 and meta["default_tick"] == 25 and
              meta["board"] == "ac880-pro" and meta["fabric_irq"] and bit == identity[0] and
              meta["bitstream_sha256"] == identity[0] and str(meta["timebase"]) == identity[1],
              "Runtime and reference hardware differ")

    def verify_table(name, rows):
        check(all(tuple(row[k] for k in matrixbench.META) == identity for row in rows),
              "Platform changed in " + name)

    for name in ("irq", "poll"):
        path = folder / f"os-{name}.csv"
        check(tuple(ipcbench.summarize(path)) == identity and records(path)[0]["wake"] == name,
              f"Notification path or board changed in {name}")
    pages = folder / "os-pages.csv"
    pagebench.summarize(pages)
    page_rows = records(pages)
    verify_table("pages", page_rows)
    check(len(page_rows) == 32 and page_rows[0]["mib"] == "32", "Unexpected page test")

    backend = records(folder / "os-teams.csv")[0]["backend"]
    series = {"teams": [], "batches": ["jobs"], "burst": ["sequence"]}
    check((folder / "os-compare.csv").exists() == (backend == "dot16"),
          "Unexpected or missing dot-product comparison")
    if backend == "dot16":
        series["compare"] = ["comparison"]
    for name, suffix in series.items():
        path = folder / f"os-{name}.csv"
        rows = records(path)
        verify_table(name, rows)
        check(list(rows[0]) == matrixbench.FIELDS + suffix and rows[-1]["trial"] == "6",
              f"Wrong matrix experiment or trial count for {name}")
        if name != "compare":
            check(all(row["backend"] == backend for row in rows), "Inconsistent matrix kernels")
        matrixbench.summarize(path)

    # These four columns come from the Windows client after both hashes
    # match. The client has no access to the PS bitstream file or PLL.
    lan = records(folder / "os-lan.csv")
    check(list(lan[0]) == ["trial", "MiB", "pl_to_pc_MiBs", "pc_to_pl_MiBs"] and
          len(lan) == 7, "LAN capture format")
    for i, row in enumerate(lan, 1):
        check(int(row["trial"]) == i and int(row["MiB"]) == 8 and
              all(0 < float(row[key]) < 1e5 for key in ("pl_to_pc_MiBs", "pc_to_pl_MiBs")),
              "Incomplete LAN sample")
    print("LAN", *(f"{k}={statistics.median(float(row[k]) for row in lan):.2f}"
                   for k in ("pl_to_pc_MiBs", "pc_to_pl_MiBs")))
    print("MoreCore OS reference measurements PASS")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--folder", type=Path, default=ROOT / "docs/measurements")
    parser.add_argument("--runtime", type=Path, help="also check the extracted runtime identity")
    args = parser.parse_args()
    verify(args.folder, args.runtime)
