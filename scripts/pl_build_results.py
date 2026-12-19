#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Verify uncached RV32 builds before comparing their wall times."""
import argparse
import csv
import hashlib
import json
from pathlib import Path
import re
from statistics import median


LUA = "d9affc3a6dd3bc084c7219f73f7c4e21e6524f5ee3138fa58b989d8d45e5e56a"
EDITED = "60769f760541805addb6b73104768a65b943d6dac4e51d0cbb95adec9a718283"
LUAC = "e08d41f2aebec3e6bc571302416184a900ac0a509dc35b4e064f249344c176bf"
UUID = r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"
TOOLS = ("bin/gcc", "libexec/gcc/riscv32-linux-musl/14.3.0/cc1", "bin/as", "bin/ld", "bin/make")


def require(valid, message):
    if not valid:
        raise ValueError(message)


def run(lines):
    header = [line for line in lines if line.startswith("PL host=")]
    require(len(header) == 1 and " arch=riscv32 " in header[0] and
            " cpus=0-25 " in header[0] and header[0].endswith(" cache=off"),
            "expected one uncached 26-hart PL build")
    require(lines.count("PL_LUA PASS") == 1, "missing or duplicate completion")
    job = re.search(r" jobs=(\d+) ", header[0])
    require(job, "missing parallelism")
    jobs = int(job[1])
    require(1 <= jobs <= 32, "invalid parallelism")
    records = [s for s in lines if s.startswith(("WALL ", "EXEC ", "BUILD ", "lua:", "luac:"))]
    require(len(records) == 15, "incorrect number of build records")
    times = []
    prefix = profile = None
    for i, (kind, objects, links) in enumerate((("uncached-full", 34, 2), ("off-edit", 1, 2),
                                                ("off-noop", 0, 0))):
        wall, executed, build, lua, luac = records[5*i:5*i+5]
        require(wall.startswith("WALL "), "unexpected measurement order")
        fields = [word.split("=", 1) for word in wall.split()[1:]]
        stats = dict(fields)
        require(len(fields) == len(stats), "duplicate measurement")
        tag = stats["tag"]
        match = re.fullmatch(rf"([a-zA-Z0-9_-]+)-{kind}-j{jobs}-O2-(order|base|pipe|fast)", tag)
        require(match and (not i or match.groups() == (prefix, profile)), "build tag mismatch")
        prefix, profile = match.groups()
        elapsed = int(stats["elapsed_us"])
        require(elapsed > 0 and stats["status"] == "0", "command failed")
        version = "Lua 5.4 +MC" if i else "Lua 5.4"
        require(executed == f"EXEC tag={tag} version={version}", "execution check failed")
        require(build == f"BUILD tag={tag} cc_count={objects} links={links} "
                f"lua={EDITED if i else LUA} luac={LUAC}", "build count or hash mismatch")
        require((lua, luac) == ("lua: OK", "luac: OK"), "incomplete output verification")
        times.append(elapsed / 1e6)
    return jobs, profile, times


def audit(text):
    lines = text.splitlines()
    marks = [i for i, line in enumerate(lines) if line.startswith("RUN ")]
    if not marks:
        require(not any(s.startswith("SERIES ") for s in lines), "missing series runs")
        jobs, profile, times = run(lines)
        return jobs, profile, [times]
    head = [s for s in lines if s.startswith("SERIES ")]
    require(len(head) == 2 and head[-1] == f"SERIES PASS runs={len(marks)}" and
            lines[-1] == head[-1], "incomplete series")
    header = re.fullmatch(r"SERIES jobs=(\d+) runs=(\d+) opt=O2 profile=(\w+) cache=off", head[0])
    require(header and int(header[2]) == len(marks), "bad series header")
    jobs, profile = int(header[1]), header[3]
    identities = [s.split(maxsplit=1)[1].split("/")[-1] for s in lines[:marks[0]]
                  if re.fullmatch(r"[0-9a-f]{64}  /.+", s)]
    require(identities == ["gcc", "cc1", "as", "ld", "make"], "missing tool identities")
    require("LUA 4f18ddae154e793e46eeab727c59ef1c0c0c2b744e7b94219710d76f530629ae"
            in lines[:marks[0]], "wrong Lua input")
    rows = []
    for i, start in enumerate(marks):
        require(lines[start] == f"RUN {i+1}", "duplicate or unordered run")
        chunk = lines[start+1:marks[i+1] if i+1 < len(marks) else -1]
        j, p, times = run(chunk)
        require((j, p) == (jobs, profile) and
                any(s.startswith(f"WALL tag=pl-r{i+1}-uncached-full-") for s in chunk),
                "configuration changed between runs")
        rows.append(times)
    return jobs, profile, rows


def accept(runtime, logs, kit=None, statuses=(), csv_path=None):
    """Combine independent complete invocations without mixing configurations."""
    meta = json.loads((runtime/"implementation.json").read_text())
    require(meta["passed"] and meta["harts"] == 26 and
            meta["cpu_profile"] == "standard" and meta["default_tick"] == 25 and
            meta["bitstream_sha256"] == hashlib.sha256((runtime/"morecore.bit").read_bytes()).hexdigest(),
            "unqualified runtime or mismatched bitstream")
    expected = None
    if kit:
        expected = tuple(hashlib.sha256((kit/name).read_bytes()).hexdigest() for name in TOOLS)
    verified, keys = set(), set()
    for path in statuses:
        raw = path.read_text(encoding="utf-8-sig")
        signature = hashlib.sha256((runtime/"SHA256SUMS").read_bytes()).hexdigest()
        bit = meta["bitstream_sha256"]
        require(re.findall(r"^RUN .+$", raw, re.M) ==
                re.findall(rf"^RUN manifest_sha256={signature} bitstream_sha256={bit} utc=\d+$", raw, re.M)
                and raw.count("RUN manifest_sha256=") == 1, "wrong PS candidate")
        guest = re.findall(rf"^GUEST boot=({UUID}) public_key_sha256=([a-f0-9]{{64}}) "
                           r"ip=[0-9.]+ free_kib=[1-9]\d*$", raw, re.M)
        require(len(guest) == 1 and "Timebase   riscv_clocksource" in raw and
                "Traceback" not in raw and "FAIL" not in raw, "need a complete PS --status record")
        if not meta["version"].startswith("0."):
            from pl_stress_results import controller
            controller(raw, runtime)
        verified.add(guest[0][0])
        keys.add(guest[0][1])
    require(len(keys) <= 1, "board SSH identity changed")
    mark, rows, ids, walls = None, [], set(), set()
    for path in logs:
        raw = path.read_text(encoding="utf-8-sig")
        jobs, profile, batch = audit(raw)
        lines = raw.splitlines()
        require("RUN 1" in lines, "use pl-series.sh for acceptance evidence")
        # A capture may have ssh/monitor output before the actual series.
        begin = next(i for i, s in enumerate(lines) if s.startswith("SERIES jobs="))
        head = lines[begin:lines.index("RUN 1")]
        system = [s for s in head if s.startswith("Linux ")]
        require(len(system) == 1 and system[0].startswith("Linux morecore 6.6.76-morecore ") and
                system[0].endswith(" riscv32 GNU/Linux"), "wrong or missing PL kernel")
        target = [s for s in head if s.startswith("TARGET ")]
        require(len(target) == 1, "missing or duplicate target")
        m = re.fullmatch(rf"TARGET timebase_hex=([0-9a-f]{{8}}) spread=([YN]) boot=({UUID})", target[0])
        require(m and int(m[1], 16) == meta["pll_hz"], "wrong target clock")
        require(not statuses or m[3] in verified, "PL boot missing from PS --status evidence")
        memory = [s.split(" flags=")[0] for s in head if s.startswith("PS normal=")]
        require(memory == ["PS normal=512 MiB HP0=64 MiB free=64512 KiB"], "memory configuration")
        tools = tuple(s[:64] for s in head if re.fullmatch(r"[0-9a-f]{64}  /.+", s))
        require(len(tools) == len(TOOLS) and (expected is None or tools == expected),
                "unexpected tools or developer kit mismatch")
        cmd = [s for s in lines[begin:] if s.startswith("earlycon=")]
        require(len(cmd) == len(batch)+1 and len(set(cmd)) == 1 and
                {"console=hvc0", "kernelcore=252M", "mc_local_first"} <= set(cmd[0].split()),
                "wrong or inconsistent kernel command line")
        filesystems = [s.split() for s in lines[begin:] if s.startswith(("tmpfs ", "/dev/mcd0 ", "overlay "))]
        require(len(filesystems) == len(batch)+1 and all(
            len(f) >= 6 and f[1].isdecimal() and int(f[1]) > 0 and f[:2] == filesystems[0][:2] and
            (f[0] != "overlay" or (f[-1] == "/" and meta.get("rootfs") == "overlay"))
            for f in filesystems),
                "filesystem changed")
        totals = [int(k) for k in re.findall(r"^MemTotal:\s+(\d+) kB$", "\n".join(lines[begin:]), re.M)]
        require(len(totals) == len(batch) and len(set(totals)) == 1 and 700*1024 < totals[0] <= 768*1024,
                "inconsistent PL memory size")
        config = (jobs, profile, tools, m[2], cmd[0], filesystems[0][:2], system[0], totals[0])
        require(mark is None or config == mark, "cannot merge different build configurations")
        mark = config
        chunks = re.split(r"^RUN \d+\r?$", raw, flags=re.M)[1:]
        require(len(chunks) == len(batch), "run boundary")
        for chunk in chunks:
            uuid = re.findall(rf"^RUN_ID ({UUID})$", chunk, re.M)
            require(re.search(r"^PL host=morecore arch=riscv32 kernel=6\.6\.76-morecore cpus=0-25 "
                              rf"compiler=/.+/bin/gcc jobs={jobs} cache=off$", chunk, re.M),
                    "unexpected compiler host or CPU count")
            available = re.findall(r"^MemAvailable:\s+(\d+) kB$", chunk, re.M)
            require(len(available) == 1 and 0 < int(available[0]) <= totals[0] and
                    re.findall(r"^SwapTotal:\s+(\d+) kB$", chunk, re.M) == ["0"], "memory or swap record")
            clocks = re.findall(r"^WALL tag=\S+ (.+)$", chunk, re.M)
            require(len(uuid) == chunk.count("RUN_ID ") == 1 and uuid[0] != m[3] and
                    uuid[0] not in ids and len(clocks) == 3 and
                    tuple(clocks) not in walls, "absent or reused measurement")
            for clock in clocks:
                record = dict(item.split("=", 1) for item in clock.split())
                require(0 < int(record["min_kib"]) <= int(record["start_kib"]) <= totals[0] and
                        0 < int(record["end_kib"]) <= totals[0] and int(record["samples"]) > 0,
                        "invalid memory measurements")
            ids.add(uuid[0])
            walls.add(tuple(clocks))
        rows.extend(batch)
    require(len(rows) >= 3, "need three complete cold builds")
    jobs, profile, tools, spread, _, filesystem, _, total_kib = mark
    full, edit, noop = map(median, zip(*rows))
    print(f"{meta['run']} n={len(rows)} -j{jobs} {profile} cc1={tools[1]} "
          f"full={full:.6f}s edit={edit:.6f}s noop={noop:.6f}s")
    require(full <= 1800 and edit <= 60, "cold or incremental median exceeds target")
    if csv_path:
        require(kit and statuses, "export requires a matching developer kit and PYNQ status")
        with csv_path.open("x", newline="", encoding="utf-8") as stream:
            writer = csv.writer(stream, lineterminator="\n")
            writer.writerow(("round", "jobs", "profile", "full_us", "edit_us", "noop_us",
                             "total_kib", "filesystem", "capacity_kib", "spread", "bitstream_sha256",
                             "gcc_sha256", "cc1_sha256", "as_sha256", "ld_sha256", "make_sha256"))
            for n, row in enumerate(rows, 1):
                writer.writerow((n, jobs, profile, *(round(t*1e6) for t in row), total_kib,
                                 *filesystem, spread, meta["bitstream_sha256"], *tools))
    print("PL native compilation PASS")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--accept", type=Path, metavar="RUNTIME",
                     help="verify three or more independent cold builds for this board runtime")
    cli.add_argument("--kit", type=Path, help="check tool hashes against the extracted native kit")
    cli.add_argument("--status", type=Path, action="append", default=[],
                     help="bind PL boot IDs to one or more PYNQ shortcheck.py --status records")
    cli.add_argument("--csv", type=Path, help="export accepted times with bitstream and tool hashes")
    cli.add_argument("logs", type=Path, nargs="+")
    args = cli.parse_args()
    if (args.kit or args.status or args.csv) and not args.accept:
        cli.error("--kit, --status and --csv need --accept")
    for path in args.logs:
        jobs, profile, rows = audit(path.read_text(encoding="utf-8-sig"))
        full, edit, noop = map(median, zip(*rows))
        print(f"{path.name} -j{jobs} {profile} n={len(rows)} median seconds "
              f"full={full:.3f} edit={edit:.3f} noop={noop:.3f}")
    if args.accept:
        accept(args.accept, args.logs, args.kit, args.status, args.csv)
