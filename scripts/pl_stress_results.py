#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Audit independent ten-minute stages and five-cycle reboot groups."""
import argparse
import csv
from decimal import Decimal
from datetime import datetime, timezone
from hashlib import sha256
import json
from pathlib import Path
import re
from statistics import median
from mc_cpio import binaries

BOOT = r"[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}"
SHA = r"[a-f0-9]{64}"
POOL = "PS normal=512 MiB HP0=64 MiB free=64512 KiB "
COMMANDS = ("mcgemm", "rv32m", "fpcheck", "schedcheck", "mcmem", "mcbuf")
CASES = ("compute", "memory", "private", "lan", "group1", "group2", "group3", "group4")
FIELDS = ("stage", "round", "elapsed_us", "bitstream_sha256", "manifest_sha256")


def require(ok, why):
    if not ok:
        raise ValueError(why)


def read(path):
    text = path.read_text(encoding="utf-8-sig")
    # The shell echoes the command with a split sentinel. The actual failure
    # would be a separate, unquoted MC-STOP-FAILED line.
    output = text.replace('/ # cd / && /sbin/mc-poweroff || echo MC-STOP-"FAILED"', '')
    require(text.strip() and not re.search(
        r"Traceback|\bFAIL(?:ED)?\b|PAUSED stage=|\x00|Kernel panic|BUG:|Oops:|WARNING: CPU:|"
        r"soft lockup|rcu.*stall|Out of memory:|I/O error|EXT4-fs (error|warning)", output),
        f"failed or damaged log {path}")
    return text


def runtime_tools(root):
    """Check the actual ramdisk, including tools not shipped as standalone files."""
    manifest = dict(row.split("  ", 1)[::-1] for row in (root/"SHA256SUMS").read_text().splitlines())
    for name in ("implementation.json", "morecore.bit", "images/initramfs.cpio.gz",
                 "images/Image-25", "examples/pl-stress.sh", "os-build.json"):
        require(sha256((root/name).read_bytes()).hexdigest() == manifest[name], "changed " + name)
    meta = json.loads((root/"implementation.json").read_text())
    require(meta["passed"] and meta["bitstream_sha256"] == manifest["morecore.bit"] and
            meta["bounded_console"] and meta["harts"] == 26 and meta["cpu_profile"] == "standard",
            "unqualified runtime")
    products = json.loads((root/"os-build.json").read_text())["products"]
    require(products["initramfs.cpio.gz"] == manifest["images/initramfs.cpio.gz"] and
            products["Image32-25"] == manifest["images/Image-25"], "OS image mismatch")
    ramdisk = dict(binaries(root/"images/initramfs.cpio.gz"))
    tools = {cmd: sha256(ramdisk["bin/"+cmd]).hexdigest() for cmd in COMMANDS}
    require(all(tools[k] == products[k] for k in COMMANDS if k in products), "ramdisk tool mismatch")
    tools["pl-stress.sh"] = manifest["examples/pl-stress.sh"]
    return tools


def stage(text, products):
    lines = text.splitlines()
    require(len(lines) >= 17, "truncated stage")
    head = re.fullmatch(rf"STAGE (compute|memory) boot=({BOOT}) seconds=600", lines[0])
    require(head and lines[2].startswith("Linux morecore 6.6.76-morecore ") and
            lines[2].endswith(" riscv32 GNU/Linux") and lines[4] in ("Y", "N") and
            {"console=hvc0", "kernelcore=252M", "mc_local_first"} <= set(lines[3].split()),
            "missing RV32 stage identity")
    kind, boot = head.groups()
    hashes = re.findall(rf"^({SHA})  (\S+)$", text, re.M)
    require(len(hashes) == 7 and len(set(name for _, name in hashes)) == 7,
            "expected one script and six tool hashes")
    require(hashes[0][0] == products["pl-stress.sh"] and Path(hashes[0][1]).name == "pl-stress.sh",
            "wrong stage script")
    require(hashes[1:] == [(products[cmd], "/bin/"+cmd) for cmd in COMMANDS], "wrong executables")
    require(lines[12].startswith(POOL) and lines[-3].startswith(POOL), "idle pool not restored")
    times, data, total = [], [], 0
    for line in lines[13:-3]:
        if not line.startswith("LOOP "):
            data.append(line)
            continue
        loop = re.fullmatch(r"LOOP (\d+) elapsed_cs=(\d+) active_cs=(\d+)", line)
        require(loop, "invalid loop")
        n, elapsed, active = map(int, loop.groups())
        require(n == len(times)+1 and elapsed > 0 and total < 60000 and active == total+elapsed,
                "loop order or active time")
        if kind == "compute":
            require(len(data) == 6 and data[0].startswith("RV32M HWCAP=M ") and
                    data[1] == "RV32M PASS 26 CPUs, 33280 pairs, 266240 instruction checks" and
                    data[2].startswith("FP PASS ilp32d ") and
                    data[3].startswith("SCHED PASS workers=26 allowed=26 rounds=12 "),
                    "incomplete compute loop")
            for size, line2 in zip((416, 512), data[4:]):
                require(line2.startswith(f"GEMM PASS m={size} k={size} n={size} workers=26 "
                                         f"checked={4*size*size} ") and
                        re.search(r"call_us=[1-9]\d*(,[1-9]\d*){3}$", line2),
                        "wrong matrix output count")
        else:
            require(len(data) == 12 and data[0].startswith("ordinary allocation 624 MiB, 8 workers") and
                    data[1].startswith("first touch + fill 159744 pages ") and
                    data[6] == "MC memory PASS 624 MiB 163577856 verified words" and
                    data[7].startswith("MC allocated 63 MiB offset=0x100000 ") and
                    data[9] == "MC shared PASS 63 MiB checksum=1ae20000" and data[-2].startswith(POOL) and
                    re.fullmatch(r"/persist/\.mc-stress\.[a-zA-Z0-9]+: OK", data[-1]),
                    "incomplete memory, pool or storage loop")
            banks = re.fullmatch(r"PS banks low=([1-9]\d*) KiB high=([1-9]\d*) KiB", data[2])
            resident = re.fullmatch(r"resident PL=([1-9]\d*) KiB PS=([1-9]\d*) KiB", data[3])
            require(banks and resident and sum(map(int, banks.groups())) == int(resident[2]) and
                    sum(map(int, resident.groups())) == 624*1024, "inconsistent page distribution")
        times.append(elapsed)
        total = active
        data.clear()
    require(not data and total >= 60000, "partial stage")
    last = re.fullmatch(rf"STAGE PASS {kind} rounds={len(times)} active_cs={total} "
                        rf"max_cs={max(times)} min_available_kib=([1-9]\d*)", lines[-1])
    require(last, "invalid stage summary")
    print(f"{kind} boot={boot} loops={len(times)} active={total/100:.2f}s "
          f"median={median(times)/100:.2f}s worst={max(times)/100:.2f}s min={last[1]} KiB")
    return kind, (tuple(digest for digest, _ in hashes), lines[2:5]), boot, [t*10000 for t in times]


def controller(text, release):
    manifest = sha256((release/"SHA256SUMS").read_bytes()).hexdigest()
    bit = sha256((release/"morecore.bit").read_bytes()).hexdigest()
    require(re.findall(r"^RUN .+$", text, re.M) ==
            re.findall(rf"^RUN manifest_sha256={manifest} bitstream_sha256={bit} utc=\d+$", text, re.M)
            and text.count("RUN manifest_sha256=") == 1, "wrong runtime or bitstream")
    guests = re.findall(rf"^GUEST boot=({BOOT}) public_key_sha256=({SHA}) ip=([0-9.]+) "
                        r"free_kib=([1-9]\d*)$", text, re.M)
    # The console backpressure probe also reads the clock during its own
    # guest command. Bind a clock to each identity instead of counting it.
    clocks = re.findall(r"^GUEST [^\n]+\nSystem +([^\n]+) UTC\nSource +(RTC|PS)\n"
                        r"RTC +[^\n]+\nTimebase +riscv_clocksource$", text, re.M)
    require(guests and len({g[1] for g in guests}) == 1 and
            len(guests) == len(clocks) == text.count("GUEST boot="), "guest identity or clock")
    version = json.loads((release/"implementation.json").read_text())["version"]
    if not version.startswith("0."):
        samples = re.findall(r"^CLOCK version=(\S+) before_ms=(\d+) pl_ms=(\d+) after_ms=(\d+)\n"
                             r"(?=GUEST boot=)", text, re.M)
        require(len(samples) == len(guests) == text.count("CLOCK version="), "missing PS sample")
        for (build, start, middle, stop), (stamp, source) in zip(samples, clocks):
            date = datetime.strptime(stamp, "%Y-%m-%d %H:%M:%S.%f").replace(tzinfo=timezone.utc)
            before, utc, after = map(int, (start, middle, stop))
            require(build == version and source == "PS" and round(date.timestamp()*1000) == utc
                    and 0 <= after-before <= 5000 and before-2000 <= utc <= after+2000,
                    "wrong PL version, PS source or time")
    return guests


def group(text, release):
    guests = controller(text, release)
    rows = re.findall(rf"^RESTART PASS group=([1-4]) round=([1-5]) boot=({BOOT}) "
                      rf"sha256=({SHA}) elapsed_ms=([1-9]\d*)$", text, re.M)
    require(len(rows) == text.count("RESTART PASS ") == 5 and
            len(guests) == 6 and len(set(g[0] for g in guests)) == 6,
            "five distinct restarts required")
    ident, _, _, sample, _ = rows[0]
    require(f"START group={ident} sha256={sample} " in text and
            text.count("FSCK PASS memory_returned=1") == text.count("MoreCore storage offline") == 5
            and text.count("GROUP PASS ") == 1 and f"GROUP PASS group={ident} rounds=5" in text,
            "incomplete group")
    batches = re.split(r"(?=^STOP group=)", text, flags=re.M)[1:]
    require(len(batches) == len(rows), "incomplete stops")
    meta = json.loads((release/"implementation.json").read_text())
    if not meta["version"].startswith("0."):
        require(all(re.search(r"FSCK PASS memory_returned=1\s+BOOT CLOCK PASS before_persist=1\s+"
                              r"CLOCK version=", segment) for segment in batches), "boot clock order")
    if meta.get("rootfs") == "overlay":
        require(text.count("ROOT PASS ") == len(rows) and all(
            re.search(r"^ROOT PASS persistent=7 volatile=3\s+RESTART PASS ", segment, re.M)
            for segment in batches), "persistent and temporary roots not verified after every restart")
    for n, row in enumerate(rows, 1):
        require(row[:4] == (ident, str(n), guests[n][0], sample), "group order or sample changed")
        segment = batches[n-1]
        require(segment.startswith(f"STOP group={ident} round={n} utc=") and
                re.search(r"MoreCore storage offline.*reboot: Power down.*Pass 5: Checking group "
                          r"summary information.*FSCK PASS memory_returned=1.*GUEST boot=" +
                          guests[n][0] + r".*RESTART PASS group=" + ident + " round=" + str(n),
                          segment, re.S), "incorrect shutdown or reboot evidence")
    print(f"group={ident} boots=5 slowest={max(int(r[4]) for r in rows)/1000:.3f}s")
    return ident, {r[2] for r in rows}, guests[0][1], guests[0][0], [int(r[4])*1000 for r in rows]


def links(private, lan, release):
    guests = controller(private, release)
    require(len({g[0] for g in guests}) == 1 and "console_dropped=2047+" in private and
            re.search(r"CONSOLE BOARD PASS 30s [1-9]\d* SSH banners", private), "console proof")
    transfers = re.findall(r"^TRANSFER (\d+) elapsed_s=([.\d]+) active_s=([.\d]+) "
                           r"MC private TCP PASS 4 MiB PS-to-PL=([.\d]+) PL-to-PS=([.\d]+) MiB/s$", private, re.M)
    total = 0.0
    for i, (n, dt, acc, fwd, rev) in enumerate(transfers, 1):
        total += float(dt)
        require(i == int(n) and min(map(float, (dt, fwd, rev))) > 0 and
                abs(total-float(acc)) <= i*0.000001, "private transfer record")
    end = re.findall(r"^PRIVATE PASS transfers=(\d+) active_s=([.\d]+) max_s=([.\d]+) "
                     r"wall_s=([.\d]+)$", private, re.M)
    require(len(end) == 1 and len(transfers) == int(end[0][0]) == private.count("TRANSFER ") and
            len(guests) == 2 + len(transfers)//10 and len(set(g[2] for g in guests)) == 1 and
            float(end[0][3]) >= float(end[0][1]) >= 600 and
            transfers[-1][2] == end[0][1] and max(float(t[1]) for t in transfers) == float(end[0][2]),
            "partial private link test")
    names = re.search(r"^LAN start=(\d+) name=([\w-]+)$", lan, re.M)
    require(names and lan.count("LAN start=") == 1, "missing or duplicate LAN identity")
    rows = re.findall(r"^LAN round=(\d+) name=([.\w-]+) ip=([.\d]+) elapsed_ms=(\d+) active_ms=(\d+) "
                      r"pl_to_pc=([.\d]+) pc_to_pl=([.\d]+)$", lan, re.M)
    ms = 0
    for i, (n, name, ip, dt, acc, fwd, rev) in enumerate(rows, 1):
        ms += int(dt)
        require(i == int(n) and ms == int(acc) and min(float(fwd), float(rev), int(dt)) > 0 and
                name == names[2]+(".local" if i%2 else "") and ip == guests[0][2], "LAN record")
    end_lan = re.findall(r"^LAN PASS rounds=(\d+) active_ms=(\d+) max_ms=(\d+) end=(\d+)$", lan, re.M)
    require(ms >= 600000 and len(rows) == lan.count("LAN round=") and
            len(end_lan) == lan.count("LAN PASS ") == 1 and
            list(map(int, end_lan[0][:3])) == [len(rows), ms, max(int(row[3]) for row in rows)] and
            lan.strip().splitlines()[-1].startswith("LAN PASS "), "partial LAN test")
    # Both controllers log whole UTC seconds. Only use these for a sanity
    # check, never instead of accumulated monotonic transfer durations.
    start = int(re.search(r"^RUN .+ utc=(\d+)$", private, re.M)[1])
    lan_start, lan_end = int(names[1]), int(end_lan[0][3])
    require((lan_end-lan_start+1)*1000 >= ms and lan_end > start and
            lan_start < start+30+float(end[0][3])+1, "LAN and private logs do not overlap")
    print(f"private n={len(transfers)} active={total:.3f}s LAN n={len(rows)} active={ms/1000:.3f}s")
    return (guests[0][1], guests[0][0], [int(Decimal(r[1])*1000000) for r in transfers],
            [int(r[3])*1000 for r in rows])


def export_times(path, runtime, results):
    """Keep timing evidence portable without saving host or session identifiers."""
    manifest = sha256((runtime/"SHA256SUMS").read_bytes()).hexdigest()
    bit = sha256((runtime/"morecore.bit").read_bytes()).hexdigest()
    with path.open("x", newline="", encoding="utf-8") as out:
        writer = csv.writer(out, lineterminator="\n")
        writer.writerow(FIELDS)
        for name in CASES:
            for index, us in enumerate(results[name], 1):
                writer.writerow((name, index, us, bit, manifest))


def replay_times(path, runtime=None):
    """Recompute published timings. Only raw evidence can pass qualification."""
    data = {name: [] for name in CASES}
    identities = set()
    with path.open(encoding="utf-8-sig", newline="") as src:
        rows = csv.reader(src)
        require(tuple(next(rows, ())) == FIELDS, "timing CSV columns")
        for name, index, us, bit, manifest in rows:
            require(name in data and index == str(len(data[name])+1) and int(us) > 0,
                    "invalid timing row")
            require(re.fullmatch(SHA, bit) and re.fullmatch(SHA, manifest), "invalid digest")
            data[name].append(int(us))
            identities.add((bit, manifest))
    require(len(identities) == 1, "mixed or absent timing identity")
    bit, manifest = identities.pop()
    if runtime:
        require(bit == sha256((runtime/"morecore.bit").read_bytes()).hexdigest() and
                manifest == sha256((runtime/"SHA256SUMS").read_bytes()).hexdigest(),
                "timings belong to another runtime")
    print(f"Timing replay only, bitstream={bit} manifest={manifest}")
    for name, times in data.items():
        if name.startswith("group"):
            require(len(times) == 5, "incomplete "+name)
        else:
            # Individual private times are rounded to the nearest us.
            slack = len(times) if name == "private" else 0
            require(sum(times)+slack >= 600000000 > sum(times[:-1])-slack, "duration of "+name)
        print(f"{name} rounds={len(times)} total={sum(times)/1e6:.3f}s "
              f"median={median(times)/1e6:.3f}s worst={max(times)/1e6:.3f}s")
    return data, bit, manifest


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("runtime", type=Path, nargs="?")
    p.add_argument("--replay-csv", type=Path, help="recompute timing summaries without raw logs or a board")
    p.add_argument("--directory", type=Path, metavar="DIR",
                   help="check completed compute, memory, private/lan, group1..4 and status-*.log files")
    p.add_argument("--stage", action="append", type=Path, default=[])
    p.add_argument("--group", action="append", type=Path, default=[])
    p.add_argument("--status", action="append", type=Path, default=[],
                   help="shortcheck.py --status log for a separate PL boot")
    p.add_argument("--links", nargs=2, type=Path, metavar=("PRIVATE", "LAN"))
    p.add_argument("--complete", action="store_true", help="require three stages and all four groups")
    p.add_argument("--csv", type=Path, help="export complete per-round timings to a new CSV file")
    a = p.parse_args()
    if a.replay_csv:
        if a.stage or a.links or a.status or a.group or a.directory or a.csv or a.complete:
            p.error("--replay-csv only accepts an optional runtime")
        replay_times(a.replay_csv, a.runtime)
        return
    if not a.runtime:
        p.error("the extracted runtime is required to verify raw logs")
    if a.csv and not a.complete:
        p.error("--csv requires --complete")
    if a.directory:
        require(a.directory.is_dir(), "no such evidence directory")
        require(not (a.stage or a.links or a.group or a.status),
                "choose an evidence directory or explicit paths")
        a.stage = [f for f in (a.directory/"compute.log", a.directory/"memory.log") if f.is_file()]
        a.group = [f for n in range(1, 5) if (f := a.directory/f"group{n}.log").is_file()]
        a.status = sorted(a.directory.glob("status-*.log"))
        network = [a.directory/"private.log", a.directory/"lan.log"]
        if all(f.is_file() for f in network):
            a.links = network
        elif any(f.exists() for f in network):
            print("Network needs both private.log and lan.log from one test.")
    require(a.directory or a.stage or a.links or a.group or a.status, "no evidence supplied")
    products = runtime_tools(a.runtime)
    stages, groups, boots, keys = set(), set(), set(), set()
    stage_boots, observed = set(), set()
    results = {}
    identity = None
    for path in a.status:
        guests = controller(read(path), a.runtime)
        require(len(guests) == 1, "expected one status reading")
        observed.add(guests[0][0])
        keys.add(guests[0][1])
    for path in a.stage:
        name, mark, boot, times = stage(read(path), products)
        require(not a.directory or name == path.stem, "wrong stage filename")
        require(name not in stages and (not identity or mark == identity), "stage mismatch")
        identity = mark
        stage_boots.add(boot)
        results[name] = times
        stages.add(name)
    if a.links:
        key, boot, results["private"], results["lan"] = links(*map(read, a.links), a.runtime)
        keys.add(key)
        observed.add(boot)
        stages.add("network")
    for path in a.group:
        n, ids, key, initial, times = group(read(path), a.runtime)
        require(not a.directory or path.stem == "group"+n, "wrong restart group filename")
        require(n not in groups and not boots & ids, "repeated group or boot")
        groups.add(n)
        results["group"+n] = times
        boots.update(ids)
        observed.add(initial)
        keys.add(key)
    require(len(keys) <= 1, "SSH identity changed")
    missing = stage_boots - boots - observed
    pending = [name for name in ("compute", "memory", "network") if name not in stages]
    pending.extend("group"+n for n in "1234" if n not in groups)
    if pending:
        print("Remaining:", ", ".join(pending))
    if missing:
        print("Need --status evidence for PL boot(s):", *sorted(missing))
    if a.complete:
        require(len(stages) == 3 and len(groups) == 4, "incomplete short qualification")
        require(not missing, "unverified PL boot, add the matching --status log")
    if a.csv:
        export_times(a.csv, a.runtime, results)
    print(f"Verified stages {len(stages)}/3, clean restarts {len(boots)}/20")


if __name__ == "__main__":
    main()
