#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Verify all six alternating pairs before comparing Rocket and MoreCore."""
import argparse
from collections import defaultdict
from pathlib import Path
import re
from statistics import median

CSV = "b7bb4960f2c837ec30217033c84516b5268a0def28e4ccd85b6bbe208e4f8b38"
TUNES = ("rocket", "morecore")
APPS = ("lua", "gemm", "knn")
OPTS = ("O2", "O3")


def require(ok, message):
    if not ok:
        raise ValueError(message)


def audit(text):
    lines = text.splitlines()
    require(lines[0].startswith("PL TUNE 6.6.76-morecore ") and lines[-1] == "PL TUNE PASS",
            "incomplete PL comparison")
    hashes = re.findall(r"^([a-f0-9]{64})  (\S+)$", text, re.M)
    names = {f"{a}-{o}-{t}" for a in APPS for o in OPTS for t in TUNES}
    names.update(("digits.dat", "expected.dat", "wall", "workload.lua"))
    require(len(hashes) == len(names) and set(k for _, k in hashes) == names, "missing binary hashes")
    require(("a88fcce34a8912ee99fb04893ce831c603fcf73799df3c49e93ec05a736beef2", "digits.dat") in hashes
            and ("358a8b5ea615a4f5b39a3810be54c058f77aff19da231cf673369a9ccab82a0a", "expected.dat") in hashes,
            "unrecognized Optdigits inputs")
    it = iter(s for s in lines if s.startswith(("CSV ", "GEMM ", "SEARCH ", "MODEL ", "WALL ")))
    rows = defaultdict(list)

    def fields(prefix):
        s = next(it, "")
        require(s.startswith(prefix+" "), "missing "+prefix)
        items = [arg.split("=", 1) for arg in s[len(prefix)+1:].split()]
        d = dict(items)
        require(len(d) == len(items), "duplicate field")
        return d

    for opt in OPTS:
        for n in range(1, 7):
            for tune in (TUNES if n % 2 else TUNES[::-1]):
                for app in APPS:
                    work = 0
                    if app == "lua":
                        require(next(it, "") == "CSV PASS "+CSV, "incorrect CSV summary")
                    elif app == "gemm":
                        m = fields("GEMM PASS")
                        require([int(m[k]) for k in ("m", "k", "n", "workers", "checked")] ==
                                [416, 416, 416, 26, 416*416*3], "matrix shape or verification")
                        values = [int(x) for x in m["call_us"].split(",")]
                        require(len(values) == 3 and min(values) > 0, "matrix timings")
                        work = int(m["setup_us"]) + sum(values) + int(m["close_us"])
                    else:
                        m = fields("MODEL")
                        require(m["kernel"] == "query" and m["workers"] == "16", "model parameters")
                        work = int(m["setup_us"])
                        for k in range(3):
                            s = fields("SEARCH")
                            require(s["kernel"] == "query" and int(s["elapsed_us"]) > 0 and
                                    [int(s[j]) for j in ("workers", "q", "round", "start", "correct",
                                                        "checked")] == [16,1797,k,0,1761,1797],
                                    "wrong search result")
                            work += int(s["elapsed_us"])
                    w = fields("WALL")
                    elapsed = int(w["elapsed_us"])
                    require(w["tag"] == f"{app}-{opt}-{tune}-{n}" and w["status"] == "0"
                            and elapsed > 0 and elapsed >= work, "wall time, order or return code")
                    rows[opt, app, tune].append(elapsed/1000)
    require(next(it, None) is None, "unexpected measurements")
    return rows


def report(rows):
    for opt in OPTS:
        for app in APPS:
            ref, mc = (rows[opt, app, t] for t in TUNES)
            delta = [100*(1-b/a) for a,b in zip(ref, mc)]
            print(f"{opt} {app} full process ms rocket={median(ref):.3f} morecore={median(mc):.3f} "
                  f"paired reduction={median(delta):+.2f}% paired range={min(delta):+.2f}..{max(delta):+.2f}% "
                  f"wins={sum(d > 0 for d in delta)}/6")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("log", type=Path)
    report(audit(cli.parse_args().log.read_text(encoding="utf-8-sig")))
