#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Run identical native IPC and private TCP probes in IRQ and polling modes."""
import argparse
import csv
from pathlib import Path
import os
import re
import statistics
import subprocess
import sys
import time

FIELDS = ("bitstream_sha256 pll_hz linux normal_MiB pool_MiB wake trial "
          "ps_ticks ticks_per_s idle_ns events burst_p50_us burst_p95_us burst_max_us "
          "idle_p50_us idle_p95_us idle_max_us ps_to_pl_MiBs pl_to_ps_MiBs").split()
LATENCY = r"MC 4 KiB {} PASS n={} p50_us=([\d.]+) p95_us=([\d.]+) max_us=([\d.]+)"
TCP = r"MC private TCP PASS 8 MiB PS-to-PL=([\d.]+) PL-to-PS=([\d.]+) MiB/s"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def tcp(mc):
    with subprocess.Popen([str(mc.path / "board/platform/mcio"), "ps", "8"],
                          stdout=subprocess.PIPE, text=True) as server:
        try:
            port = int(server.stdout.readline())
            require(0 < port < 65536, "Invalid private port")
            guest = mc.run(f"mcio pl 8 {port}")
            result, _ = server.communicate(timeout=15)
            match = re.search(TCP, result)
            require(not server.returncode and match and "MC private TCP guest PASS" in guest,
                    "TCP data verification failed")
            return match.groups()
        finally:
            if server.poll() is None:
                server.terminate()


def measure():
    from morecore import MoreCore
    base = Path(__file__).resolve().parent
    require(os.geteuid() == 0, "Run with the privileged PYNQ interpreter")
    require(Path("/run/morecore-platform/owner").read_text().strip() == str(base),
            "Run from the package controlling PL Linux")
    mc = MoreCore(base)
    mc._ready()
    params = Path("/sys/module/mcps/parameters")

    def param(name):
        return (params / name).read_text().strip()

    pid = int(subprocess.check_output(["systemctl", "show", "--value", "-p", "MainPID",
                                       "morecore-io.service"]))
    require(pid > 1, "PS backend not running")
    stat = Path(f"/proc/{pid}/stat")

    def ticks():
        fields = stat.read_text().split()
        require(fields[1] == "(mcservice)", "PS backend changed")
        return int(fields[13]) + int(fields[14])

    irq = param("fabric_enabled")
    ident = [mc.info["bitstream_sha256"], mc.info["pll_hz"], mc.run("uname -r").strip(),
             param("ram_mib"), param("mib"), "irq" if irq == "Y" else "poll"]
    writer = csv.writer(sys.stdout, lineterminator="\n")
    writer.writerow(FIELDS)
    for trial in range(1, 6):
        # Take process CPU time over all threads, normalized to one ARM core.
        start, t0 = ticks(), time.monotonic_ns()
        time.sleep(6)
        elapsed, cpu = time.monotonic_ns() - t0, ticks() - start
        prev = int(param("fabric_events"))
        report = mc.run("mcbuf latency")
        row = []
        for kind, n in (("burst", 256), ("idle", 128)):
            match = re.search(LATENCY.format(kind, n), report)
            require(match, "RPC result missing")
            row.extend(match.groups())
        row.extend(tcp(mc))
        count = (int(param("fabric_events")) - prev) & 0xffffffff
        require(param("fabric_enabled") == irq and bool(count) == (irq == "Y"),
                "PL-to-PS notification path changed")
        writer.writerow(ident + [trial, cpu, os.sysconf("SC_CLK_TCK"), elapsed, count] + row)
        sys.stdout.flush()


def summarize(path):
    with path.open(newline="") as f:
        reader = csv.DictReader(f)
        require(reader.fieldnames == FIELDS, "Invalid capture columns")
        rows = list(reader)
    require(len(rows) == 5, "Expected five complete trials")
    ident = [rows[0][k] for k in FIELDS[:6]]
    require(ident[-1] in ("irq", "poll"), "Unknown wake mode")
    require(re.fullmatch("[a-f0-9]{64}", ident[0]), "Invalid bitstream hash")
    cpus = []
    for trial, r in enumerate(rows, 1):
        require([r[k] for k in FIELDS[:6]] == ident and int(r["trial"]) == trial, "Trial identity")
        require(int(r["idle_ns"]) >= 6_000_000_000 and int(r["ticks_per_s"]) > 0 and
                int(r["ps_ticks"]) >= 0, "CPU times")
        cpus.append(1e11 * int(r["ps_ticks"]) / (int(r["idle_ns"]) * int(r["ticks_per_s"])))
        require((int(r["events"]) > 0) == (r["wake"] == "irq"), "Unexpected IRQ count")
        for kind in ("burst", "idle"):
            require(0 < float(r[kind+"_p50_us"]) <= float(r[kind+"_p95_us"]) <=
                    float(r[kind+"_max_us"]) < 15e6, "Invalid latency distribution")
        require(all(0 < float(r[k]) < 1e5 for k in FIELDS[-2:]), "Invalid TCP rates")
    print(path.name, *ident[1:], f"idle_cpu_pct={statistics.median(cpus):.3f}",
          *(f"{k}={statistics.median(float(r[k]) for r in rows):.2f}" for k in FIELDS[11:]))
    return ident[:-1]


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--measure", action="store_true", help="write raw trials to standard output on ARM")
    cli.add_argument("captures", type=Path, nargs="*", help="summarize CSV captures on any host")
    args = cli.parse_args()
    if args.measure and not args.captures:
        measure()
    elif args.captures and not args.measure:
        require(len({tuple(summarize(p)) for p in args.captures}) == 1, "Different platform settings")
    else:
        cli.error("choose --measure or one or more input CSV files")
