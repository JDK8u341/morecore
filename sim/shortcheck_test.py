#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exercise the offline short-test audit with copies of a real evidence set."""
import argparse
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path)
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    checker = Path(__file__).resolve().parents[1]/"scripts/pl_stress_results.py"
    tests = 0

    def check(passed, message, complete=True, extra=()):
        nonlocal tests
        cmd = [sys.executable, "-B", str(checker), str(args.runtime), "--directory", str(work)]
        if complete:
            cmd.append("--complete")
        proc = subprocess.run(cmd+list(extra), text=True, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT)
        if (proc.returncode == 0) != passed or message not in proc.stdout:
            raise RuntimeError(f"expected {passed} {message}, got {proc.returncode}\n{proc.stdout}")
        tests += 1

    with tempfile.TemporaryDirectory(prefix="mc-short-") as tmp:
        work = Path(tmp)
        check(True, "Remaining: compute, memory, network, group1, group2, group3, group4", False)
        check(False, "incomplete short qualification")
        for path in args.directory.glob("*.log"):
            (work/path.name).write_bytes(path.read_bytes())
        check(True, "Verified stages 3/3, clean restarts 20/20")
        csv = work/"times.csv"
        check(True, "Verified stages 3/3", extra=("--csv", str(csv)))
        saved = csv.read_bytes()
        check(False, "File exists", extra=("--csv", str(csv)))
        if csv.read_bytes() != saved:
            raise RuntimeError("overwrote published evidence")
        replay = [sys.executable, "-B", str(checker), str(args.runtime), "--replay-csv", str(csv)]
        for contents, expected in ((saved, True), (saved[:saved.rfind(b"\n",0,-1)], False),
                                   (saved.replace(b"compute,1,", b"compute,2,", 1), False),
                                   (saved.replace(b"private,", b"other,", 1), False)):
            csv.write_bytes(contents)
            p = subprocess.run(replay, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            if (not p.returncode) != expected or b"Verified stages" in p.stdout:
                raise RuntimeError("bad timing replay result")
            tests += 1
        csv.write_bytes(saved)
        p = subprocess.run(replay+["--complete"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if not p.returncode:
            raise RuntimeError("CSV cannot be used for full qualification")
        tests += 1
        check(False, "choose an evidence directory or explicit paths", extra=("--stage", "compute.log"))
        for name in ("compute", "memory", "private", "lan", "group1", "group2", "group3", "group4"):
            path = work/(name+".log")
            saved = path.rename(path.with_suffix(".partial"))
            check(True, "Remaining: "+("network" if name in ("private", "lan") else name), False)
            check(False, "incomplete short qualification")
            saved.rename(path)

        def change(name, pattern, replacement, message):
            path = work/(name+".log")
            original = path.read_text(encoding="utf-8-sig")
            changed, count = re.subn(pattern, replacement, original, count=1, flags=re.M)
            if not count or original == changed:
                raise RuntimeError("no matching input for "+pattern)
            path.write_text(changed)
            check(False, message)
            path.write_text(original)

        change("compute", r"^STAGE PASS.*", "", "invalid stage summary")
        change("compute", r"^LOOP \d+ .*\n(?=PS normal=)", "", "partial stage")
        change("memory", r"^LOOP 1 ", "LOOP 2 ", "loop order")
        change("memory", r"^PS banks low=\d+", "PS banks low=4", "inconsistent page distribution")
        change("compute", r"^[0-9a-f]{64}(?=  /bin/fpcheck$)", "0"*64, "wrong executables")
        change("memory", r"^([0-9a-f]{64})(?=  \S*pl-stress.sh$)", "f"*64, "wrong stage script")
        change("compute", r"boot=[0-9a-f-]{36}", "boot=00000000-0000-4000-8000-000000000000",
               "unverified PL boot")
        change("group1", "FSCK PASS", "FSCK incomplete", "incomplete group")
        if "ROOT PASS persistent=" in (work/"group1.log").read_text():
            change("group1", r"^ROOT PASS .*$", "", "persistent and temporary roots")
            change("group2", r"^ROOT PASS persistent=7", "ROOT PASS persistent=6",
                   "persistent and temporary roots")
            change("group3", r"^ROOT PASS (.*)volatile=3", r"ROOT PASS \1volatile=2",
                   "persistent and temporary roots")
        change("group2", r"bitstream_sha256=[0-9a-f]{64}", "bitstream_sha256="+"0"*64, "wrong runtime")
        change("group3", r"public_key_sha256=[0-9a-f]{64}", "public_key_sha256="+"0"*64,
               "guest identity or clock")
        change("group4", r"^GROUP PASS.*", "MC-STOP-FAILED", "failed or damaged log")
        if "CLOCK version=" in (work/"group1.log").read_text():
            change("group1", r"^CLOCK version=\S+", "CLOCK version=other", "wrong PL version")
            change("group2", r"^Source +PS$", "Source     RTC", "PS source")
            change("group3", r"pl_ms=\d+", "pl_ms=1", "PS source")
            change("group4", r"^BOOT CLOCK PASS .*", "", "boot clock order")
            change("private", r"^CLOCK version=.*", "", "missing PS sample")
        change("private", r"^TRANSFER 2 ", "TRANSFER 1 ", "private transfer record")
        change("lan", r"max_ms=\d+", "max_ms=0", "partial LAN test")
        change("lan", r"end=\d+", "end=1", "LAN and private logs do not overlap")
        change("lan", r"^LAN round=1 name=[^ ]+", "LAN round=1 name=other", "LAN record")
        (work/"group2.log").write_bytes((work/"group1.log").read_bytes())
        check(False, "wrong restart group filename")
    print(f"Short qualification audit PASS {tests} checks, originals untouched")


if __name__ == "__main__":
    main()
