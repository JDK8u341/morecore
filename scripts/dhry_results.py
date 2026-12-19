#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Audit the two alternating PL Dhrystone comparisons without publishing boot IDs."""
import argparse
from hashlib import sha256
from pathlib import Path
import re
from shutil import copytree
from statistics import median
from tempfile import TemporaryDirectory

from evidence import WORKERS, read, save
from platform_evidence import FIELDS, capture, replay
from score import check


PAIRS = (("image", "musl"), ("asm", "builtin"))
NAMES = sum(PAIRS, ())
IDENTITY = ("variant", "executable_sha256")


def audit(folder):
    info = list(read(folder/"programs.csv", IDENTITY))
    check([k for k, _ in info] == list(NAMES) and len(set(h for _, h in info)) == 4
          and all(re.fullmatch("[0-9a-f]{64}", h) for _, h in info), "program identities")
    spans = {}
    scores = {}
    systems = set()
    for name, digest in info:
        print(name, digest)
        here = folder/name
        scores[name] = replay(here)
        check(len(scores[name]) == 15, "trial count")
        for row in read(here/"os-trials.csv", FIELDS):
            check(row[2] == "26", "physical cores")
            systems.add((row[-3], row[-1]))
        for _, trial, _, _, _, a, b in read(here/"os-workers.csv", WORKERS):
            key = name, int(trial)
            left, right = spans.get(key, (int(a), int(b)))
            spans[key] = min(left, int(a)), max(right, int(b))
    check(len(systems) == 1, "mixed bitstreams or clock targets")
    end = 0
    for pair in PAIRS:
        for i in range(1, 16):
            for name in (pair if i % 2 else pair[::-1]):
                start, stop = spans[name, i]
                check(start > end, "incorrect pair order or overlapping measurements")
                end = stop
    for key in NAMES:
        print(f"{key:8} {median(scores[key]):.3f} aggregate DMIPS")
    print("PASS 60 trials, 1,560 validated CPU intervals")


def export(folder, raw, build, implementation):
    with TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        ids = []
        boots = set()
        configs = set()
        for name in NAMES:
            log = raw/(name + ".log")
            text = log.read_text()
            check(text.strip().endswith("Pair complete") and text.count("Pair complete") == 1,
                  "incomplete comparison")
            boot, = re.findall(r"^Boot ([0-9a-f-]{36})$", text, re.M)
            boots.add(boot)
            configs.add(tuple(text.splitlines()[1:3]))
            identity, = re.findall(r"^Executable ([0-9a-f]{64})  \S+$", text, re.M)
            path = build/("images/dhrystone" if name == "image" else "dhrystone-" + name)
            check(sha256(path.read_bytes()).hexdigest() == identity, f"{name} build mismatch")
            ids.append((name, identity))
            capture(tmp/name, log, implementation)
        check(len(boots) == len(configs) == 1, "mixed boots or operating systems")
        save(tmp/"programs.csv", IDENTITY, ids)
        audit(tmp)
        copytree(tmp, folder)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("folder", type=Path)
    cli.add_argument("--capture", nargs=3, type=Path, metavar=("LOGS", "BUILD", "IMPLEMENTATION_JSON"))
    args = cli.parse_args()
    if args.capture:
        export(args.folder, *args.capture)
    else:
        audit(args.folder)
