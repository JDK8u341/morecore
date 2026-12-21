#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""On-board qualification of an already running MoreCore OS instance."""
import argparse
import os
from pathlib import Path
import re
import secrets
import shlex
import socket
import subprocess
import time
from morecore import MoreCore

base = Path(__file__).resolve().parent


def require(value, msg):
    if not value:
        raise RuntimeError(msg)


def check_console(mc, seconds):
    """Fill the diagnostic FIFO on purpose. Require a matching qualified bitstream."""
    require(mc.info.get("bounded_console"), "This bitstream lacks the console timeout")
    require(5 <= seconds <= 3600, "Use 5..3600 seconds")
    mc._ready()
    state = mc.status()["raw"]
    require("console_dropped=0 " in state, "Use a fresh boot with no previous drops")
    marker = "console-" + secrets.token_hex(8)
    folder = "/tmp/" + marker
    # Only the PL generates the traffic and checks the disk. Do not consume
    # the console until the private link and timebase have both made progress.
    worker = ("set -e; sleep 2; "
              "dd if=/dev/zero bs=1024 count=12 2>/dev/null | tr '\\000' '*' >/dev/console; "
              "d=$(mktemp /persist/.console-test.XXXXXXXX); "
              "trap 'rm -f \"$d\"' EXIT; "
              "dd if=/dev/urandom of=\"$d\" bs=4096 count=32 2>/dev/null; "
              "test \"$(wc -c <\"$d\")\" -eq 131072; sha256sum \"$d\" >hash; "
              "sync; sha256sum -c hash; rv32m; mcclock; echo " + marker)
    launch = ("set -e; test -c /dev/console; mountpoint -q /persist; "
              f"mkdir -m 700 {folder}; cd {folder}; "
              f"sh -c {shlex.quote(worker)} >result 2>&1 </dev/null &")
    mc.run(launch)
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        state = mc.status()["raw"]
        if "console_dropped=2047+" in state:
            break
        time.sleep(0.5)
    require("console_dropped=2047+" in state, "Did not observe saturated diagnostic FIFO")
    print("Console intentionally full", state, flush=True)
    first = int(re.search(r"cycles=(\d+)", state)[1])
    busy = time.monotonic()
    count = 0
    while time.monotonic() - busy < seconds:
        with socket.create_connection(("10.88.0.2", 22), timeout=5) as stream:
            banner = stream.makefile("rb").readline(256)
            require(banner.startswith(b"SSH-2.0-"), "SSH banner unavailable")
        count += 1
        time.sleep(min(5, max(0, busy+seconds-time.monotonic())))
    state = mc.status()
    last = int(re.search(r"cycles=(\d+)", state["raw"])[1])
    require(last-first >= (seconds-1)*mc.info["timebase"], "PL timebase stopped")
    require(state["state"] & 32, "A concurrent reader drained the console")
    report = mc.run(f"cd {folder} && cat result")
    print(report.strip(), flush=True)
    require(marker in report and "OK" in report and f"RV32M PASS {mc.n} CPUs" in report and
            "riscv_clocksource" in report, "PL checks under backpressure did not finish")
    mc.run(f"cd {folder} && rm hash result && cd / && rmdir {folder}")
    require(mc.run(f"echo {marker}").strip() == marker, "console recovery")
    print(f"CONSOLE BOARD PASS {seconds}s {count} SSH banners, {last-first} PL cycles, "
          "disk, RV32M, clock, command recovery", flush=True)


def check(large, io=False, require_fabric=False, console=0, rtc=False):
    mc = MoreCore(base)
    require(mc.platform and mc.info["passed"], "An HP0 runtime package is required")
    require(os.geteuid()==0, "Run under the privileged PYNQ interpreter")

    def pl(cmd, timeout=180):
        out = mc.run("set -e; " + cmd, timeout=timeout)
        print(out.strip(), flush=True)
        return out

    mc._ready()
    print(mc.status()["raw"], flush=True)
    print(mc.clock(), flush=True)
    if console:
        check_console(mc, console)
        return
    pl("neofetch --no-color; uname -m; cat /proc/cmdline; ip -4 addr")
    clock = pl("mcclock")
    require("Timebase   riscv_clocksource" in clock.splitlines() and
            "Source     PS" in clock.splitlines(), "PL clock needs a synchronized PS")
    if rtc:
        require(mc.info.get("pl_i2c") and mc.info["board"] == "ac880-pro", "AC880 Pro RTC required")
        pl("test -c /dev/rtc0; grep -i pcf8563 /sys/class/rtc/rtc0/name; hwclock -ur")
    pl("ptecheck; mcgemm test")
    isa = pl("rv32m")
    require(f"RV32M PASS {mc.n} CPUs" in isa, "RV32M instruction checks")
    upstream = pl("uname -r").strip() == mc.info.get("upstream")
    if upstream:
        pl('grep "^mc_platform " /proc/modules; test "$(cat /proc/sys/kernel/modules_disabled)" = 1')
    stats = mc.memory()
    remote, pool, free = stats["ram_mib"], stats["pool_mib"], stats["free_kib"]
    features, irq, events = stats["features"], stats["irq"], stats["events"]
    print(f"PS normal={remote} MiB HP0={pool} MiB free={free} KiB flags={features:#x} "
          f"irq={irq} events={events}", flush=True)
    require(remote==int(Path("/sys/module/mcps/parameters/ram_mib").read_text()),
            "Guest and PS disagree about ordinary memory")
    require(pool==int(Path("/sys/module/mcps/parameters/mib").read_text()),
            "Guest and PS disagree about shared memory")
    require(free==(pool-1)*1024, "Close other shared-memory users before testing")
    if features & 256:
        require(f"DOT16 PASS {mc.n} CPUs" in isa, "Xmorecore DOT16 checks")
    require(bool(irq)==bool(features&8)==mc.info["event_irq"], "IRQ configuration mismatch")
    params = Path("/sys/module/mcps/parameters")
    fabric = (params/"fabric_enabled").read_text().strip() == "Y"
    require(not fabric or mc.info["fabric_irq"], "Unexpected fabric IRQ")
    require(fabric or not require_fabric, "Expected the PL-to-PS interrupt path")
    before = int((params/"fabric_events").read_text())
    print("PS wakeup:", "fabric IRQ" if fabric else "timer fallback", flush=True)
    mem = pl("head -4 /proc/meminfo; grep -E 'zone +Normal|zone +Movable|start_pfn:' /proc/zoneinfo")
    total = int(re.search(r"MemTotal:\s+(\d+)",mem)[1])
    require(0 < (256+remote)*1024-total < 32768, "Unexpected system memory size")
    if remote:
        require(re.search(r"start_pfn:\s+589824\b", mem), "MOVABLE must start at 0x90000000")
    df = pl("mountpoint -q /root; mountpoint -q /persist; "
            "grep '^overlay / overlay rw,' /proc/mounts; "
            "test \"$HISTFILE\" = /run/mc-console.history; "
            "test \"$(stat -c %d /root)\" = \"$(stat -c %d /persist)\"; "
            "df -k / /tmp /dev/shm /run /persist /root")
    for path, blocks in (("/run",8192),("/tmp",32768),("/dev/shm",32768)):
        require(any(len(row.split())>=6 and row.split()[-1]==path and
                    row.split()[1]==str(blocks) for row in df.splitlines()), "bad df for "+path)
    sizes = {cols[-1]: int(cols[1]) for cols in map(str.split, df.splitlines())
             if len(cols) == 6 and cols[1].isdigit() and cols[0] in ("overlay","/dev/mcd0")}
    require(sizes.get("/", 0) == sizes.get("/persist") == sizes.get("/root") and sizes["/"] > 0,
            "df must identify /, /persist and /root separately with shared capacity")
    subprocess.run(["ping","-c","3","-W","3","10.88.0.2"],check=True)
    if features&4:
        pl("ip -4 addr show eth0 | grep -w inet; cat /run/mcname.log")
    pl("fpcheck; vmcheck; smpcheck 64 256; handoff 4096")
    if upstream:
        # Mainline uses its ordinary page allocator. It has no mc_local_first policy.
        pl("mcmem 8 1; mcmem 8 1 stream")
    else:
        require("PL=8192 KiB PS=0 KiB" in pl("mcmem 8 1"), "First-touch locality")
        if remote:
            require("PL=0 KiB PS=8192 KiB" in pl("mcmem 8 1 stream"), "Streaming locality")
    for kind in ("zero", "stream-zero"):
        report = pl(f"mcmem 8 {min(8,mc.n)} {kind}")
        require("MC zero PASS 2048 pages" in report, "Discarded anonymous page was not cleared")
    pl("mcbuf test; mcbuf 1")
    subprocess.run([str(base/"board/platform/mcverify"),str(mc.n)],check=True)
    print(mc.compute(min(4,pool-1),mc.n,64), flush=True)
    if mc.info.get("worker") == "sw/mc_matmul.c":
        for size in (104, 132, 160, 208, 256):
            subprocess.run([str(base/"board/platform/mcmatrix"),str(size),str(mc.n)],check=True)
    if io:
        pl("mcbuf latency")
        pl("mcio disk 8")
        pl("mcio root 8")
        with subprocess.Popen([str(base/"board/platform/mcio"),"ps","8"],
                              stdout=subprocess.PIPE, universal_newlines=True) as server:
            try:
                port = int(server.stdout.readline())
                require(0 < port < 65536, "Invalid test port")
                pl(f"mcio pl 8 {port}")
                report, _ = server.communicate(timeout=15)
                require(not server.returncode and "MC private TCP PASS" in report, "TCP data mismatch")
                print(report.strip(), flush=True)
            finally:
                if server.poll() is None:
                    server.terminate()
    if large:
        avail = int(re.search(r"MemAvailable:\s+(\d+)",pl("head -4 /proc/meminfo"))[1])//1024
        size = min(192 + remote,(avail-32)//8*8)
        require(size >= 128 and (remote < 128 or size > 256), "Free more RAM before --large")
        result = pl(f"mcmem {size} {min(8,mc.n)}",timeout=600)
        if size > 448:
            banks = re.search(r"PS banks low=(\d+) KiB high=(\d+) KiB", result)
            require(banks and 0 < int(banks[1]) <= 192*1024 and
                    (size-448)*1024 <= int(banks[2]) <= (remote-192)*1024,
                    "Failed to exercise both PS RAM banks within the requested grant")
        pl(f"mcbuf {pool-1}",timeout=360)
    status = pl("mcbuf status")
    require(f"free={free} KiB" in status, "Shared allocation leaked")
    if irq:
        require(int(re.search(r"events=(\d+)",status)[1])>events, "No PS event delivered")
    if fabric:
        after = int((params/"fabric_events").read_text())
        require((params/"fabric_enabled").read_text().strip() == "Y" and after != before,
                "Fabric IRQ lost, check UIO ownership, service journal and hardware routing")
        print("PS fabric events during tests", (after-before) & 0xffffffff, flush=True)
    mc._ready()
    print("MoreCore OS hardware checks PASS", flush=True)


if __name__=="__main__":
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--large",action="store_true",help="stress both memory pools, run on an idle board")
    cli.add_argument("--io",action="store_true",help="verify an 8 MiB temporary write and bidirectional TCP")
    cli.add_argument("--require-fabric",action="store_true",help="also require actual PL-to-PS interrupts")
    cli.add_argument("--rtc", action="store_true", help="also probe the optional AC880 Pro RTC")
    cli.add_argument("--console",type=int,default=0,metavar="SECONDS",
                     help="only test a saturated console on a fresh, protected platform")
    args=cli.parse_args()
    if args.console and (args.large or args.io or args.require_fabric or args.rtc):
        cli.error("--console is a standalone test")
    check(args.large, args.io, args.require_fabric, args.console, args.rtc)
