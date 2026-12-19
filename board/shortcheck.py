#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""One independent PL qualification stage. Run from PYNQ against a verified kit."""
import argparse
from datetime import datetime, timezone
import hashlib
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import time


def require(ok, what):
    if not ok:
        raise RuntimeError(what)


def check_guest(mc):
    mc._ready()
    pool = mc.memory()
    require((pool["ram_mib"], pool["pool_mib"], pool["free_kib"]) ==
            (512, 64, 63 * 1024), "expected 512 MiB RAM and an idle 64 MiB pool")
    before = time.time_ns() // 1000000
    reply = mc.run("set -e; test \"$(uname -r)\" = 6.6.76-morecore; "
                   "test ! -e /run/mc-unsynced; grep '^VERSION_ID=' /etc/os-release; "
                   "test \"$(cat /sys/devices/system/cpu/online)\" = 0-25; "
                   "mountpoint -q /root; mountpoint -q /persist; "
                   "grep -q '^overlay / overlay rw,' /proc/mounts; "
                   "test -s /run/mcname.ip; test -s /run/dropbear.pid; "
                   "cat /proc/sys/kernel/random/boot_id; sha256sum /run/ssh/host.pub; "
                   "cat /run/mcname.ip; awk '/^MemAvailable:/{print $2}' /proc/meminfo; "
                   "mcclock; dmesg | grep -Ei 'Kernel panic|BUG:|Oops:|WARNING: CPU:|"
                   "soft lockup|rcu.*stall|Out of memory:|I/O error|EXT4-fs (error|warning)' "
                   "&& exit 1; true")
    after = time.time_ns() // 1000000
    version, boot, key, ip, free, *clock = reply.splitlines()
    require(version == "VERSION_ID="+mc.info["version"], "wrong PL release")
    require(re.fullmatch(r"[a-f0-9-]{36}", boot) and
            re.fullmatch(r"[a-f0-9]{64}  /run/ssh/host.pub", key), "guest identity")
    require(len(clock) == 4 and clock[3] == "Timebase   riscv_clocksource" and
            clock[1] == "Source     PS", "expected synchronized PS time at boot")
    stamp = datetime.strptime(clock[0], "System %Y-%m-%d %H:%M:%S.%f UTC")
    utc = round(stamp.replace(tzinfo=timezone.utc).timestamp()*1000)
    require(0 <= after-before <= 5000 and before-2000 <= utc <= after+2000,
            "PL time outside PS sampling window")
    print(f"CLOCK version={mc.info['version']} before_ms={before} pl_ms={utc} after_ms={after}",
          flush=True)
    require(int(free) > 0, "missing memory reading")
    print(f"GUEST boot={boot} public_key_sha256={key.split()[0]} ip={ip} free_kib={free}",
          *clock, sep="\n", flush=True)
    return boot, key


def pause_if_requested(stop_file, stage, completed, cleanup=None):
    """Check only at a safe boundary, never between stop, fsck and boot."""
    if stop_file and stop_file.exists():
        if cleanup:
            cleanup()
        print(f"PAUSED stage={stage} completed={completed}", flush=True)
        raise SystemExit(130)


def cycle_group(mc, group, stop_file=None):
    # Never reboot after a failed stop, a busy disk or a login in progress.
    # No automatic FPGA reload, raw reset or detach on failure.
    stage = f"group{group}"
    pause_if_requested(stop_file, stage, 0)
    boot, key = check_guest(mc)
    boots = {boot}
    leaf = ".mc-reboot-" + secrets.token_hex(12)
    path = "/persist/" + leaf
    dirs = "/ /etc /usr/local/bin /home /opt /var/lib /root"
    volatile = "/run /tmp /dev/shm"
    response = mc.run(f"set -e; umask 077; set -C; "
                      f"dd if=/dev/urandom bs=4096 count=64 status=none >{path}; "
                      f"test \"$(wc -c <{path})\" = 262144; "
                      f"for d in {dirs}; do echo {leaf} >$d/{leaf}; done; "
                      f"sync; sha256sum {path}")
    sha = response.split()[0]
    require(re.fullmatch(r"[a-f0-9]{64}", sha), "missing initial digest")
    print(f"START group={group} sha256={sha} sample={path}", flush=True)

    def cleanup():
        mc.run(f"rm -f {path} && for d in {dirs} {volatile}; do "
               f"rm -f $d/{leaf} || exit 1; done && sync")

    for n in range(1, 6):
        pause_if_requested(stop_file, stage, n-1, cleanup)
        begin = time.monotonic()
        mc.run("set -e; set -C; awk '$2 ~ /:0016$/ && $4 == \"01\" {exit 1}' /proc/net/tcp; "
               f"for d in {volatile}; do echo {n} >$d/{leaf}; done; "
               f"echo '{sha}  {path}' | sha256sum -c -; sync")
        pause_if_requested(stop_file, stage, n-1, cleanup)
        print(f"STOP group={group} round={n} utc={int(time.time())}", flush=True)
        shutdown = mc.stop()
        print(shutdown, flush=True)
        require("MoreCore storage offline" in shutdown and not Path("/sys/module/mcps").exists()
                and not Path("/run/morecore-platform").exists(), "incomplete shutdown")
        print(mc._host("bash", "platform.sh", "fsck", privileged=True), flush=True)
        print("FSCK PASS memory_returned=1", flush=True)
        log = mc.boot(tick=25, shared_mib=64, ram_mib=512, lan=True)
        require(re.search(r"(?m)^Clock source PS\r?$[\s\S]*^PS disk mounted on /persist\."
                          r"[\s\S]*^MoreCore Linux ready\r?$", log), "boot confirmation or PS time")
        print("BOOT CLOCK PASS before_persist=1", flush=True)
        boot, actual = check_guest(mc)
        require(boot not in boots and actual == key, "boot ID repeated or host key changed")
        boots.add(boot)
        rc = mc.run(f"set -e; for d in {dirs}; do grep -qxF {leaf} $d/{leaf}; done; "
                    f"for d in {volatile}; do test ! -e $d/{leaf}; done; "
                    f"echo '{sha}  {path}' | sha256sum -c -")
        require(rc.strip() == path + ": OK", "persistent sample changed")
        print("ROOT PASS persistent=7 volatile=3", flush=True)
        print(f"RESTART PASS group={group} round={n} boot={boot} sha256={sha} "
              f"elapsed_ms={int(1000*(time.monotonic()-begin))}", flush=True)
    cleanup()
    print(f"GROUP PASS group={group} rounds=5", flush=True)


def network(mc, stop_file=None):
    # Run alongside LinkStress.ps1 from a second computer. Neither stage
    # uses a task scheduler, startup service or saved credentials.
    from oscheck import check_console
    pause_if_requested(stop_file, "network", 0)
    identity = check_guest(mc)
    check_console(mc, 30)
    active = maximum = count = 0
    before = time.monotonic()
    while active < 600:
        pause_if_requested(stop_file, "network", count)
        start = time.monotonic()
        with subprocess.Popen([str(mc.path/"board/platform/mcio"), "ps", "4"],
                              stdout=subprocess.PIPE, text=True) as server:
            try:
                port = int(server.stdout.readline())
                require(1024 <= port <= 65535, "private data port")
                output = mc.run(f"mcio pl 4 {port}", timeout=90)
                require("MC private TCP guest PASS" in output, "PL receive check")
                result, _ = server.communicate(timeout=10)
                require(not server.returncode and "MC private TCP PASS 4 MiB" in result,
                        "PS receive check")
            finally:
                if server.poll() is None:
                    server.kill()
                    server.wait()
        dt = time.monotonic() - start
        active += dt
        maximum = max(maximum, dt)
        count += 1
        print(f"TRANSFER {count} elapsed_s={dt:.6f} active_s={active:.6f} {result.strip()}",
              flush=True)
        if count % 10 == 0:
            require(check_guest(mc) == identity, "guest changed")
    require(check_guest(mc) == identity, "guest changed")
    print(f"PRIVATE PASS transfers={count} active_s={active:.6f} max_s={maximum:.6f} "
          f"wall_s={time.monotonic()-before:.6f}", flush=True)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--runtime", type=Path, default=Path(__file__).resolve().parent)
    p.add_argument("--stop-file", type=Path,
                   help="if this path exists, pause before starting the next complete cycle")
    mode = p.add_mutually_exclusive_group(required=True)
    mode.add_argument("--restart-group", type=int, choices=range(1, 5),
                      help="perform five clean stop/fsck/start cycles on an idle PL")
    mode.add_argument("--network", action="store_true", help="run console and private traffic")
    mode.add_argument("--status", action="store_true", help="read the current identity only")
    args = p.parse_args()
    if args.status and args.stop_file:
        p.error("--stop-file only applies to a restart group or the network stage")
    root = args.runtime.resolve(strict=True)
    require(os.geteuid() == 0, "use the privileged PYNQ interpreter")
    require((root/"implementation.json").is_file(), "missing runtime")
    require(Path("/run/morecore-platform/owner").read_text().strip() == str(root),
            "choose the running installation")
    os.environ.setdefault("XILINX_XRT", "/usr")
    sys.path.insert(0, str(root))
    from morecore import MoreCore
    mc = MoreCore(root)
    require(mc.info["passed"] and mc.info["bounded_console"] and mc.n == 26,
            "unqualified runtime")
    digest = hashlib.sha256((root/"SHA256SUMS").read_bytes()).hexdigest()
    print(f"RUN manifest_sha256={digest} bitstream_sha256={mc.info['bitstream_sha256']} "
          f"utc={int(time.time())}", flush=True)
    if args.network:
        network(mc, args.stop_file)
    elif args.restart_group:
        cycle_group(mc, args.restart_group, args.stop_file)
    else:
        check_guest(mc)


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as e:
        if e.stdout:
            print(e.stdout.decode(errors="replace") if isinstance(e.stdout, bytes) else e.stdout,
                  file=sys.stderr)
        raise
