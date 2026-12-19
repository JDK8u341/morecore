#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Replay 1.0.0 measurements without a board. Check all inputs before packaging."""
import argparse
import csv
from pathlib import Path
import re
from statistics import median

from evidence import read, WORKERS
from platform_evidence import FIELDS, replay as dmips
from pl_clients_results import replay as clients
from pl_search_results import report, replay as search
from pl_stress_results import CASES, FIELDS as SHORT, replay_times
from qualification_replay import matrix, native
from release_100 import BIT, MANIFEST, MEASUREMENTS, PROGRAMS, TOOLS, digest
from score import check, TARGET_DMIPS


TABLES = ("os-trials", "os-workers", "gemm", "gemm-auto", "native", "search", "clients",
          "short", "boot-clock", "offset", "links", "memory")
BASE = Path(__file__).resolve().parents[1]/"docs/measurements"/MEASUREMENTS
BOOT = ("group", "round", "source", "span_ms", "pl_from_start_ms", "manifest_sha256")
OFFSET = ("sample", "span_ns", "pl_minus_ps_ns")
LINKS = ("path", "round", "mib_each_way", "to_pl_mib_s", "from_pl_mib_s")
MEMORY = ("round","pl_kib","ps_low_kib","ps_high_kib","fill_ms","fill_mib_s",
          "pl_check_ms","pl_check_mib_s","ps_check_ms","ps_check_mib_s","pool_alloc_ms",
          "pl_release_mib_s","ps_invert_mib_s","pl_verify_mib_s","free_pool_kib","elapsed_us")


def published(folder):
    names = {k+".csv" for k in TABLES}
    check({s.name for s in folder.glob("*.csv")} == names, "missing or unexpected table")
    rows = (folder/"SHA256SUMS").read_text(encoding="ascii").splitlines()
    check(len(rows) == len(names) and rows == [digest(folder/n)+"  "+n for n in sorted(names)],
          "changed table, check the original qualification attachment")


def application_tests(folder):
    scores = dmips(folder)
    check(len(scores) == 15 and median(scores) >= TARGET_DMIPS, "DMIPS threshold")
    for row in read(folder/"os-trials.csv", FIELDS):
        check(row[2] == "26" and row[-3] == "164285714" and row[-1] == BIT,
              "unexpected core count, clock or bitstream")
    order, prior, finish = [], 0, 0
    for record in read(folder/"os-workers.csv", WORKERS):
        trial, cpu, left, right = map(int, (record[1], *record[-3:]))
        if cpu == 0:
            prior, finish = finish, 0
        check(left > prior, "overlapping or duplicated throughput trials")
        finish = max(finish, right)
        order.append((trial, cpu))
    check(order == [(n, cpu) for n in range(1,16) for cpu in range(26)], "worker order")
    for kind in ("gemm", "gemm-auto"):
        binary = matrix(folder/(kind+".csv"), "164285714", "767704", "N",
                        auto=kind.endswith("-auto"), accept=True)
        check(binary == PROGRAMS["mcgemm"], "matrix program changed")
    report(search(folder/"search.csv"))
    clients(folder/"clients.csv")


def builds(folder):
    path = folder/"native.csv"
    memory, spread = native(path, BIT, accept=True)
    check((memory,spread) == ("767704","N"), "wrong kernel memory or scheduler")
    with path.open(newline="", encoding="ascii") as src:
        rows = list(csv.DictReader(src))
    check(len(rows) == 3, "expected three build trials")
    for row in rows:
        check([row[k] for k in ("jobs","profile","filesystem","capacity_kib")] ==
              ["3","order","tmpfs","393216"], "changed native build settings")
        check(all(row[k+"_sha256"] == sha for k,sha in TOOLS.items()), "wrong developer kit")


def clock_tests(folder):
    windows = []
    for group, index, source, duration, when, manifest in read(folder/"boot-clock.csv", BOOT):
        g, n = divmod(len(windows), 5)
        check((group,index,source,manifest) == (str(g+1),str(n+1),"PS",MANIFEST),
              "boot sequence or time source")
        span, value = int(duration), int(when)
        check(0 < span <= 5000 and -2000 <= value <= span+2000, "clock outside controller interval")
        windows.append((span,value))
    check(len(windows) == 20, "incomplete clock coverage")
    outside = max(max(0, value-span, -value) for span,value in windows)
    print(f"PS clock at 20 restarts, longest observation {max(w[0] for w in windows)} ms, "
          f"maximum distance outside observation {outside} ms")
    intervals = []
    for index, duration, value in read(folder/"offset.csv", OFFSET):
        span, diff = int(duration), int(value)
        check(index == str(len(intervals)+1) and 0 < span <= 250000000 and
              abs(diff) <= 2000000000+span//2, "invalid live PS sample")
        intervals.append((span,diff))
    check(len(intervals)==31, "live PS sample count")
    span, delta = min(intervals, key=lambda r:r[0])
    print(f"PL minus PS {delta/1e6:+.4f} ms at minimum round trip {span/1e6:.4f} ms")


def memory_tests(path, intervals):
    rows = list(read(path, MEMORY))
    check(len(rows)==len(intervals)>0, "missing memory measurements")
    for i, (row, elapsed) in enumerate(zip(rows,intervals), 1):
        check(all(re.fullmatch(r"[0-9]{1,10}(\.[0-9]{2})?", value) and float(value)>0
                  for value in row), "invalid memory measurement")
        pl, low, high = map(int,row[1:4])
        check(row[0]==str(i) and int(row[-1])==elapsed and pl+low+high == 624*1024 and
              pl<=256*1024 and low<=192*1024 and high<=320*1024 and
              all(k%4==0 for k in (pl,low,high)) and row[-2]=="64512", "memory pages or pool")
        spent = 0
        for col,kib in ((4,624*1024),(6,pl),(8,low+high)):
            ms, rate = int(row[col]), float(row[col+1])
            # The board emits elapsed seconds to 0.001 s and throughput to
            # 0.01 MiB/s. Allow only the uncertainty from those two roundings.
            check((rate-.005)*(ms-.5)<=kib*1000/1024<=(rate+.005)*(ms+.5),
                  "memory checked byte count and rate disagree")
            spent += ms
        check((spent+int(row[10])-2)*1000 < elapsed, "memory stages exceed whole loop")
    middle = [median(float(row[k]) for row in rows) for k in (5,7,9,10,11,12,13)]
    print("Memory fill, PL and PS read+check %.3f / %.3f / %.3f MiB/s, 63 MiB pool allocation "
          "%.1f ms, PL release / ARM invert / PL verify %.3f / %.3f / %.3f MiB/s" % tuple(middle))


def stability(folder):
    path = folder/"short.csv"
    times, bit, manifest = replay_times(path)
    check((bit, manifest) == (BIT, MANIFEST), "incorrect short-test payload")
    check([r[0] for r in read(path, SHORT)] ==
          [stage for stage in CASES for _ in times[stage]], "unexpected stage order")
    memory_tests(folder/"memory.csv",times["memory"])
    with (folder/"links.csv").open(newline="", encoding="ascii") as src:
        rows = csv.reader(src)
        check(tuple(next(rows, ())) == LINKS, "link fields")
        for channel, size in (("private","4"), ("lan","8")):
            forward, reverse = [], []
            for i in range(1, len(times[channel])+1):
                row = next(rows, [])
                check(len(row) == 5 and row[:3] == [channel,str(i),size] and
                      all(re.fullmatch(r"[0-9]{1,5}(?:\.[0-9]{1,6})?", x) and float(x) > 0
                          for x in row[3:]), "invalid bidirectional transfer")
                forward.append(float(row[3]))
                reverse.append(float(row[4]))
            print(f"{channel} each way {len(forward)*int(size)} MiB, median "
                  f"to / from PL {median(forward):.3f} / {median(reverse):.3f} MiB/s")
        check(next(rows, None) is None, "unexpected transfer")
    clock_tests(folder)


def replay(folder=BASE):
    published(folder)
    application_tests(folder)
    builds(folder)
    stability(folder)
    print("PASS MoreCore OS 1.0.0 offline replay. Live qualification requires original board logs.")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--folder", type=Path, default=BASE)
    replay(cli.parse_args().folder)
