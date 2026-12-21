#!/usr/bin/env python3
"""Exercise Linux drivers, disk persistence and actual SSH across tuned and upstream boots."""
import hashlib
import json
import os
import socket
import struct
import select
from pathlib import Path
import subprocess as sp
import sys
from tempfile import TemporaryDirectory
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "board"))
import storage


def run(*args, **kw):
    return sp.run(args, check=True, **kw)


def wait_for(proc, path, text, timeout=40):
    until = time.monotonic() + timeout
    while time.monotonic() < until and proc.poll() is None:
        if text in path.read_bytes():
            return
        time.sleep(0.1)
    raise RuntimeError(f"{text!r} not found in {path}")


def terminate(proc):
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(5)
        except sp.TimeoutExpired:
            proc.kill()
            proc.wait()


def compute():
    run(os.environ["MC_TEST_VERIFY"], "4", timeout=60)
    for harts in (1, 4):
        output = run(os.environ["MC_TEST_CLIENT"], "2", str(harts), "8",
                     timeout=60, stdout=sp.PIPE)
        results = json.loads(output.stdout)
        assert len(results["passes"]) == 2 and results["harts"] == harts
        assert all(p["checked"] == 524288 for p in results["passes"])
    if "MC_TEST_MATRIX" in os.environ:
        for n in (4, 28, 104, 128, 132, 160, 164, 208, 252, 256, 416, 512):
            run(os.environ["MC_TEST_MATRIX"], str(n), "4", timeout=60)
        for n, count in ((4, 4096), (28, 17), (104, 8), (164, 5), (208, 3)):
            run(os.environ["MC_TEST_MATRIX"], str(n), "4", "team", str(count), timeout=60)
    print("Native libmorecore PASS: 1 and 4 harts, two verified transfers each")


def names():
    for name, group, port in (("morecore.local", "224.0.0.251", 5353),
                              ("morecore", "224.0.0.252", 5355)):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.bind(("192.0.2.1", 0))
            s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton("192.0.2.1"))
            s.settimeout(0.65)
            q = b"".join(bytes([len(x)]) + x.encode() for x in name.split(".")) + b"\0"
            msg = struct.pack("!6H", 2026, 0, 1, 0, 0, 0) + q + struct.pack("!HH", 1, 1)
            for _ in range(9):
                s.sendto(msg, (group, port))
                try:
                    data, src = s.recvfrom(500)
                except socket.timeout:
                    continue
                assert src == ("192.0.2.2", port)
                assert struct.unpack("!6H", data[:12]) == (2026, 0x8400 if port == 5353 else 0x8000, 1, 1, 0, 0)
                assert data[12:12+len(q)] == q and data.endswith(socket.inet_aton(src[0]))
                print("PL name PASS", name, src)
                break
            else:
                raise RuntimeError(f"no reply to {name}")
            # An unrelated name must never receive an answer.
            s.sendto(msg.replace(b"morecore", b"noanswer"), (group, port))
            assert not select.select([s], [], [], 0.15)[0]


def conflict():
    # Fully isolated namespace. Exercise unicast-response mDNS, compression,
    # known-answer suppression and the behavior of a second board on this LAN.
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        peer = ("192.0.2.2", 5353)
        s.bind(("192.0.2.1", 5353))
        s.settimeout(2)
        q = b"\x08MoreCore\x05Local\0"
        name = b"\xc0\x0c"
        query = (struct.pack("!6H", 0, 0, 2, 0, 0, 0) + q +
                 struct.pack("!HH", 28, 1) + name + struct.pack("!HH", 1, 0x8001))
        def expect_response():
            s.sendto(query, peer)
            data, src = s.recvfrom(500)
            assert src == peer and data[:12] == struct.pack("!6H", 0, 0x8400, 0, 1, 0, 0)
            assert data[12:] == (q.lower() + struct.pack("!HHIH", 1, 0x8001, 120, 4) +
                                  socket.inet_aton(peer[0]))
        def expect_silence(packet):
            s.sendto(packet, peer)
            assert not select.select([s], [], [], 0.25)[0]
        expect_response()
        known = (struct.pack("!6H", 0, 0, 1, 1, 0, 0) + q +
                 struct.pack("!HH", 1, 0x8001) + name + struct.pack("!HHIH", 1, 1, 65, 4) +
                 socket.inet_aton(peer[0]))
        expect_silence(known)
        def foreign(ttl):
            return (struct.pack("!6H", 0, 0x8400, 0, 1, 0, 0) + q +
                    struct.pack("!HHIH", 1, 0x8001, ttl, 4) + socket.inet_aton("192.0.2.1"))
        s.sendto(foreign(0), peer)
        expect_response()
        s.sendto(foreign(120), peer)
        expect_silence(query)
        print("mDNS PASS: compressed QU, known-answer suppression, goodbye and name conflict")


def busy_mount(pl, console, ssh):
    # Refuse to shut down with a busy shell, another process or an extra mount.
    pl.stdin.write(b"\ncd /persist && ! mc-poweroff && mountpoint -q /root && "
                   b'mountpoint -q /persist && echo busy-rollback-"ok"; cd /\n')
    pl.stdin.flush()
    wait_for(pl, console, b"busy-rollback-ok", 12)
    pl.stdin.write(b"sleep 60 & p=$!; sleep 0.2; ! mc-poweroff && echo job-blocked-\"ok\"; kill $p; wait $p\n"
                   b"mount -t tmpfs -o size=1m tmpfs /mnt && ! mc-poweroff && "
                   b'umount /mnt && echo mount-blocked-"ok"\n')
    pl.stdin.flush()
    wait_for(pl, console, b"job-blocked-ok", 12)
    wait_for(pl, console, b"mount-blocked-ok", 12)
    run(*ssh, "set -e; cd /persist; sha256sum -c /root/test.sha256; "
        "kill -0 $(cat /run/mcworker.pid); kill -0 $(cat /run/dropbear.pid)", timeout=12)
    print("Busy ext4 PASS: cwd, job and extra mount refused; SSH, data and worker survived")


def persistent_root(ssh, first, upstream):
    cmd = """set -eu
        grep '^overlay / overlay rw,' /proc/mounts
        mountpoint -q /root; mountpoint -q /persist
        test "${HISTFILE:-}" != /run/mc-console.history
        test "$(stat -c %d /root)" = "$(stat -c %d /persist)"
        test "$(stat -c %d /etc)" = "$(stat -c %d /)"
        test "$(stat -c %d /)" != "$(stat -c %d /persist)"
        test "$(stat -f -c %b /)" = "$(stat -f -c %b /persist)"
        test -L /var/run
        test "$(stat -c %a /var/tmp)" = 1777
        mounted() { df -k "$1" | awk 'NR == 2 {print $NF}'; }
        test "$(mounted /root)" = /root
        test "$(mounted /persist/root)" = /persist
        test "$(mounted /var/run)" = /run
        test "$(mounted /bin/sh)" = /
        test "$(mounted /dev/mcd0)" = /persist
        test "$(cd /root && mounted .)" = /root
        ! df /definitely-absent >/dev/null 2>&1 || exit 1
        for d in /tmp /run /dev/shm; do
            mountpoint -q "$d"; test ! -e "$d/transient"; touch "$d/transient"
        done
    """
    if first:
        cmd += """echo custom >>/etc/hosts
            rm /etc/motd
            echo config >/etc/mc-setting
            echo app >/opt/demo
            echo home >/home/data
            echo state >/var/lib/test
            echo rootfs >/root-level
            echo user >/root/profile
            echo saved-history >/root/.ash_history
            echo '#!/bin/sh' >/usr/local/bin/greet
            echo 'echo hello' >>/usr/local/bin/greet
            chmod 755 /usr/local/bin/greet
            ln -s /opt/demo /usr/local/lib/demo
            rm /etc/resolv.conf; echo custom-dns >/etc/resolv.conf
            echo keep >/var/tmp/keep
            mv /var/log /var/renamed-log
            test ! -e /var/log
            echo log >/var/renamed-log/service
            ln /var/tmp/keep /var/lib/linked
            ln -s /root/profile /home/alias
            sync
        """
    else:
        cmd += """grep -qx custom /etc/hosts; test ! -e /etc/motd
            grep -qx config /etc/mc-setting; grep -qx app /usr/local/lib/demo
            grep -qx home /home/data; grep -qx state /var/lib/test
            grep -qx rootfs /root-level; grep -qx user /persist/root/profile
            test "$(cat /root/.ash_history)" = saved-history
            test "$(greet)" = hello; grep -qx custom-dns /etc/resolv.conf
            test ! -e /var/log; grep -qx log /var/renamed-log/service
            grep -qx keep /var/tmp/keep
            test "$(stat -c %i /var/lib/linked)" = "$(stat -c %i /var/tmp/keep)"
            test "$(mounted /home/alias)" = /root
            test "$(mounted /root/profile)" = /root
            test "$(mounted /persist/root/profile)" = /persist
            test "$(mounted /etc/hosts)" = /
            test "$(mounted /usr/local/lib/demo)" = /
        """
        if upstream:
            cmd += "grep -qx tick100 /var/lib/renamed; test ! -e /var/lib/before"
        else:
            cmd += "echo tick100 >/var/lib/before; mv /var/lib/before /var/lib/renamed; sync"
    run(*ssh, cmd, timeout=25)
    print("Persistent root PASS", "create" if first else "restore",
          "stock" if upstream else "tuned")


def clock_net(ssh):
    """Only speak to the PL under test on the isolated private TAP."""
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as srv:
        srv.bind(("10.88.0.1", 123))
        # Deliberately move only the disposable guest five seconds behind.
        target = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 5))
        proc = sp.Popen([*ssh, f"set -e; mcclock set {target}; mcclock ntp 10.88.0.1; "
                         "grep -qx NTP /run/mc-clock; date -u +%s"], stdout=sp.PIPE, text=True)
        try:
            limit, sent = time.monotonic() + 30, 0
            while proc.poll() is None and time.monotonic() < limit:
                if not select.select([srv], [], [], 0.1)[0]:
                    continue
                pkt, src = srv.recvfrom(1024)
                assert src[0] == "10.88.0.2" and len(pkt) >= 48 and pkt[0] & 7 == 3
                now = time.time_ns()
                ntp = struct.pack("!II", (now//10**9 + 2208988800) & 0xffffffff,
                                  ((now % 10**9) << 32)//10**9)
                reply = struct.pack("!BBBbII4s", 0x24, 2, 4, -20, 0, 10, b"TEST")
                srv.sendto(reply + ntp + pkt[40:48] + ntp + ntp, src)
                sent += 1
            out, _ = proc.communicate(timeout=3)
            assert sent and not proc.returncode and abs(int(out.splitlines()[-1]) - time.time()) < 2, out
            print("PL NTP PASS: private reply, guest UTC corrected, source recorded")
        finally:
            terminate(proc)


def standalone(images, tuned=False, rtc=0):
    """Boot with local RAM and console only, without any PS process."""
    log = Path(("rtc-" if rtc else "") + ("native.log" if tuned else "standalone.log"))
    kernel = images / ("Image32-25" if tuned else "upstream/Image")
    version = b"6.6.76-morecore" if tuned else b"6.6.76"
    options = []
    if rtc:
        # The bus pins are simulated in the test-only OpenSBI firmware.
        # Use the actual release tree for the RTC description.
        run("qemu-system-riscv32", "-M", "virt,dumpdtb=rtc.dtb", "-m", "256M", "-smp", "4",
            "-display", "none", "-monitor", "none", "-serial", "none", "-bios", os.environ["MC_BIOS"])
        if "fw-cfg@10100000" in sp.check_output(["fdtget", "-l", "rtc.dtb", "/"], text=True):
            run("fdtput", "-r", "rtc.dtb", "/fw-cfg@10100000")
        input_tree = next((images / "upstream").glob("mc*-100.dtb"))
        run("fdtput", "-t", "x", "rtc.dtb", "/", "test,rtc-mode", str(int(rtc)))
        run("fdtput", "-cp", "rtc.dtb", "/i2c/rtc@51")
        for node, prop, fmt in (("/i2c", "compatible", "s"), ("/i2c", "#address-cells", "x"),
                                ("/i2c", "#size-cells", "x"), ("/i2c/rtc@51", "compatible", "s"),
                                ("/i2c/rtc@51", "reg", "x")):
            value = sp.check_output(["fdtget", "-t", fmt, input_tree, node, prop], text=True).strip()
            run("fdtput", "-t", fmt, "rtc.dtb", node, prop, value)
        options = ["-dtb", "rtc.dtb"]
    with log.open("wb") as out:
        pl = sp.Popen(["qemu-system-riscv32", "-M", "virt", "-m", "256M", "-smp", "4",
                       "-bios", os.environ["MC_BIOS"], "-kernel", kernel, *options,
                       "-initrd", images / "upstream/initramfs.cpio.gz",
                       "-append", "earlycon=sbi console=ttyS0 rdinit=/init panic=-1",
                       "-nographic", "-monitor", "none", "-no-reboot"],
                      stdin=sp.PIPE, stdout=out, stderr=sp.STDOUT)
        try:
            wait_for(pl, log, b"MoreCore Linux ready")
            if tuned:
                assert b"morecore: first PTE visible=1 local flush threshold=1" in log.read_bytes()
                if rtc == 0:
                    pl.stdin.write(b'\nf=/sys/module/fair/parameters/mc_spread; '
                                   b'for val in N Y N; do echo "$val" >"$f" && grep -qx "$val" "$f" && '
                                   b'taskset 5 schedcheck 6 && taskset 8 schedcheck 3 && '
                                   b'schedcheck 4 || break; done; echo probe-"spread-done"\n')
                    pl.stdin.flush()
                    wait_for(pl, log, b"probe-spread-done", 35)
                    data = log.read_bytes()
                    assert data.count(b"SCHED PASS workers=6 allowed=2") == 3
                    assert data.count(b"SCHED PASS workers=3 allowed=1") == 3
                    assert data.count(b"SCHED PASS workers=4 allowed=4") == 3
                    print("PL scheduler PASS disabled, enabled, restored, sparse and single-CPU affinity")
            if rtc == 1:
                assert b"Clock source RTC" in log.read_bytes()
                pl.stdin.write(b'\nmcclock && test -c /dev/rtc && test ! -e /run/mc-unsynced && '
                               b'grep -q pcf8563 /sys/class/rtc/rtc0/name && '
                               b'hwclock -ur | grep 2028-02-29 && ! mcclock set 2039-02-29T12:10:10Z && '
                               b'mcclock set 2040-02-29T12:11:12Z && mcclock save && '
                               b'mcclock set 2029-01-01T00:00:00Z && hwclock -su && '
                               b'date -u +%F | grep 2040-02-29 && grep -qx RTC /run/mc-clock && '
                               b'echo rtc-"roundtrip-pass"\n')
                pl.stdin.flush()
                wait_for(pl, log, b"rtc-roundtrip-pass", 15)
                print("PCF8563 PASS", version.decode(), "SBI pins, RTC to system, save, 2040 leap day")
            else:
                assert b"Clock source image (unsynced)" in log.read_bytes()
                if rtc:
                    problem = {2: b"RTC low voltage", 3: b"RTC did not advance reliably",
                               4: b"SDA or SCL held low", 5: b"write error"}[rtc]
                    assert problem in log.read_bytes(), problem
                    print("RTC fault detected", rtc, problem.decode())
                read_test = b'hwclock -r && ' if rtc == 3 else b'! hwclock -r && '
                pl.stdin.write(b'\ntest -e /run/mc-unsynced && ! mcclock save && ' + read_test +
                               b'! mcclock sync && ! mcclock boot && '
                               b'mcclock set 2028-01-01T00:00:00Z && test ! -e /run/mc-unsynced && '
                               b'echo clock-"fallback-pass"\n')
                pl.stdin.flush()
                wait_for(pl, log, b"clock-fallback-pass", 12)
                if rtc == 2:
                    pl.stdin.write(b'\nmcclock save && hwclock -r | grep 2028-01-01 && '
                                   b'echo rtc-"voltage-recovery"\n')
                    pl.stdin.flush()
                    wait_for(pl, log, b"rtc-voltage-recovery", 8)
                print("Clock fallback PASS", version.decode(), "RTC mode", rtc, "no HP0, manual UTC")
            stock_check = (b"" if tuned else b"test ! -e /sys/module/mc_platform && "
                           b"test ! -e /sys/module/fair/parameters/mc_spread && ")
            pl.stdin.write(b'\ntest "$(uname -r)" = ' + version + b' && ' + stock_check +
                           b'test ! -e /dev/mcshm && test ! -e /dev/mcd0 && '
                           b'test ! -e /sbin/mc_platform.ko && test ! -e /sbin/mc-init && '
                           b'test ! -e /bin/mcworker && test ! -e /bin/dropbearmulti && '
                           b'rv32m && fpcheck && ptecheck && mcgemm test && df -k / && mc-poweroff\n')
            pl.stdin.flush()
            assert pl.wait(timeout=40) == 0
            for text in (b"RV32M PASS 4 CPUs", b"PTE PASS 4 CPUs", b"PL GEMM scalar reference PASS",
                         b"MoreCore storage offline"):
                assert text in log.read_bytes()
            print("Standalone Linux", version.decode(), "PASS, RV32M, FP, COW and remap, no PS services")
        except BaseException:
            print(log.read_text(errors="replace")[-2300:])
            raise
        finally:
            terminate(pl)


def boot(images, first, upstream=False, fault=None):
    # Directly share the guest's RAM file with the same PS backend that
    # runs on ARM. The emulated supervisor uses the release kernel as-is.
    kernel = images / ("upstream/Image" if upstream else ("Image32-25" if first else "Image32"))
    archive = images / ("upstream/hp0/initramfs.cpio.gz" if upstream else "initramfs.cpio.gz")
    end = 0x8e000000 + archive.stat().st_size
    run("fdtput", "-t", "x", "virt.dtb", "/chosen", "linux,initrd-end", f"{end:x}")
    policy = "" if upstream else " mc_local_first"
    if not upstream and not first:
        policy += " mc_mmu=off"
    ram = Path("virt.ram")
    with ram.open("wb") as f:
        f.truncate(832 << 20)
    console, service = Path("console.log"), Path("service.log")
    with service.open("wb") as out, console.open("wb") as log:
        ps = sp.Popen([os.environ["MC_TEST_SERVICE"], "disk.img", "client.pub", "lan"],
                      stdout=out, stderr=sp.STDOUT)
        pl = None
        try:
            wait_for(ps, service, b"Ready:", 5)
            run("ip", "addr", "add", "10.88.0.1/30", "dev", "mcps0")
            run("ip", "link", "set", "mcps0", "up")
            pl = sp.Popen(["qemu-system-riscv32", "-M", "virt,memory-backend=ram0",
                           "-object", "memory-backend-file,id=ram0,size=832M,mem-path=virt.ram,share=on",
                           "-smp", "4", "-m", "832M", "-bios", os.environ["MC_BIOS"],
                           "-dtb", "virt.dtb", "-kernel", kernel,
                           "-device", f"loader,file={archive},addr=0x8e000000,force-raw=on",
                           "-append", "earlycon=sbi console=ttyS0 rdinit=/init panic=-1 kernelcore=252M" + policy,
                           "-nographic", "-monitor", "none", "-no-reboot"],
                          stdin=sp.PIPE, stdout=log, stderr=sp.STDOUT)
            if fault == "layout":
                wait_for(pl, console, b"MoreCore recovery:")
                assert b"MoreCore Linux ready" not in console.read_bytes()
                assert b"SSH public keys enabled" not in console.read_bytes()
                pl.stdin.write(b'\ntest ! -e /run/dropbear.pid && cd / && mc-poweroff\n')
                pl.stdin.flush()
                assert pl.wait(timeout=25) == 0
                assert b"MoreCore storage offline" in console.read_bytes()
                print("Bad disk PASS: recovery console, no SSH or false readiness, clean stop")
                return
            wait_for(pl, console, b"MoreCore Linux ready")
            assert b"SSH public keys enabled" in console.read_bytes()
            assert b"Clock source PS" in console.read_bytes()
            assert (b"morecore: first PTE visible=1 local flush threshold=1" in console.read_bytes()) == first
            ssh = ["ssh", "-F", "/dev/null", "-i", "client", "-o", "IdentitiesOnly=yes",
                   "-o", "UserKnownHostsFile=known", "-o", "GlobalKnownHostsFile=/dev/null",
                   "-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
                   "-o", "StrictHostKeyChecking=" + ("accept-new" if first else "yes"),
                   "root@10.88.0.2"]
            clock = run(*ssh, "mcclock; date -u +%s", stdout=sp.PIPE, text=True, timeout=20)
            assert "Source     PS" in clock.stdout
            assert abs(int(clock.stdout.splitlines()[-1]) - time.time()) < 5
            print("Live PS time PASS", clock.stdout.splitlines()[0:2])
            if fault == "interrupt":
                # Disposable virtual board only. Stop QEMU after durable writes,
                # leaving the ext4 journal dirty; the host and its cache stay up.
                run(*ssh, "set -e; dd if=/dev/urandom of=/var/lib/durable bs=4096 count=32; "
                    "sha256sum /var/lib/durable >/root/durable.sha; sync", timeout=25)
                pl.kill()
                pl.wait(timeout=10)
                return
            if fault == "recover":
                run(*ssh, "set -e; sha256sum -c /root/durable.sha; grep -qx custom /etc/hosts; "
                    "test ! -e /etc/motd; grep -qx tick100 /var/lib/renamed", timeout=20)
                assert b"recovery complete" in console.read_bytes()
                print("Simulated guest interruption PASS: ext4 replay and synced content")
            persistent_root(ssh, first, upstream)
            pl.stdin.write(b'\ntest "$HISTFILE" = /run/mc-console.history && echo console-history-"ok"\n')
            pl.stdin.flush()
            wait_for(pl, console, b"console-history-ok", 12)
            run(*ssh, 'test "$(cat /root/.ash_history)" = saved-history', timeout=12)
            if first:
                clock_net(ssh)
                cmd = ("set -e; uname -m; rv32m; neofetch --compact; df -k / /tmp /dev/shm /persist; "
                       "grep -E 'zone +Normal|zone +Movable|start_pfn:' /proc/zoneinfo; "
                       "grep -Eq 'start_pfn: +589824$' /proc/zoneinfo; "
                       "mcmem 16 2 >/tmp/local; cat /tmp/local; grep -q 'PL=16384 KiB PS=0 KiB' /tmp/local; "
                       "mcmem 16 2 stream >/tmp/stream; cat /tmp/stream; grep -q 'PL=0 KiB PS=16384 KiB' /tmp/stream; "
                       "mcmem 8 4 zero; mcmem 8 4 stream-zero; "
                       "mcmem 624 4 >/tmp/wide; cat /tmp/wide; grep -q 'PS banks low=' /tmp/wide; "
                       "mcbuf test; mcbuf latency; mcio disk 2; mcio root 2; "
                       "mcbuf 4; cd /persist; dd if=/dev/urandom of=test bs=64k count=32; "
                       "sha256sum test >/root/test.sha256; sync")
            else:
                cmd = "set -e; cd /persist; sha256sum -c /root/test.sha256; mcbuf 1"
            if upstream:
                cmd += ('; test "$(uname -r)" = 6.6.76; grep "^mc_platform " /proc/modules; '
                        'test "$(cat /proc/sys/kernel/modules_disabled)" = 1; '
                        'rv32m; mcmem 544 4; mcbuf test; df -h / /persist')
            run(*ssh, cmd + "; ptecheck", timeout=160)
            if upstream:
                compute()
            if first:
                # A live SSH user must not lose the disk or the daemon.
                run(*ssh, "cd / && ! mc-poweroff && mountpoint -q /root && "
                    "mountpoint -q /persist && test -s /run/dropbear.pid", timeout=10)
                busy_mount(pl, console, ssh)
                compute()
                with sp.Popen([os.environ["MC_TEST_IO"], "ps", "2"], stdout=sp.PIPE) as server:
                    try:
                        port = int(server.stdout.readline())
                        run(*ssh, f"mcio pl 2 {port}", timeout=60)
                        report, _ = server.communicate(timeout=15)
                        assert not server.returncode and b"MC private TCP PASS" in report
                        print(report.decode().strip())
                    finally:
                        if server.poll() is None:
                            server.terminate()
            # Exercise the second NIC, DHCP callback and both ring wraps.
            run(*ssh, "for i in 1 2 3 4 5 6 7 8; do ip -4 addr show eth0 | "
                "grep -F '192.0.2.2/' && exit 0; sleep 1; done; cat /run/dhcp.log; exit 1",
                timeout=25)
            direct = ssh[:-1] + ["root@192.0.2.2"]
            names()
            if first:
                conflict()
                run(*direct, "grep -F 'morecore.local already in use' /run/mcname.log", timeout=12)
                bad = direct.copy()
                bad[bad.index("client")] = "unauthorized"
                result = sp.run([*bad, "true"], stderr=sp.PIPE, timeout=15)
                assert result.returncode and b"Permission denied" in result.stderr, result.stderr
            payload = os.urandom(512 * 1024)
            result = run(*direct, "cat >/tmp/wire && cat /tmp/wire", input=payload,
                         stdout=sp.PIPE, timeout=50)
            assert result.stdout == payload
            print("LAN SSH round trip", hashlib.sha256(result.stdout).hexdigest())
            pl.stdin.write(b"\ncd / && mc-poweroff\n")
            pl.stdin.flush()
            assert pl.wait(timeout=30) == 0
            assert b"MoreCore storage offline" in console.read_bytes()
        except BaseException:
            if pl and pl.poll() is None and b"MoreCore Linux ready" in console.read_bytes():
                run("ip", "-4", "neigh")
                pl.stdin.write(b"\nip route; ip neigh; grep '^Tcp:' /proc/net/snmp; cat /run/dhcp.log /run/mcname.log\n")
                pl.stdin.flush()
                time.sleep(0.5)
            print(console.read_text(errors="replace")[-2400:])
            raise
        finally:
            if pl:
                terminate(pl)
            terminate(ps)
            print(service.read_text(errors="replace")[-500:])
    run("e2fsck", "-fn", "disk.img", stdout=sp.DEVNULL)


def test():
    if len(sp.check_output(["ip", "-o", "link", "show"]).splitlines()) != 1:
        raise RuntimeError("Run via platform_qemu.sh in a fresh network namespace")
    images = Path(os.environ["MC_IMAGES"]).resolve()
    run("ip", "link", "set", "lo", "up")
    standalone(images)
    standalone(images, tuned=True)
    if any((images / "upstream").glob("mc*-100.dtb")) and \
            "i2c" in sp.check_output(["fdtget", "-l", next((images / "upstream").glob("mc*-100.dtb")),
                                      "/"], text=True).split():
        standalone(images, rtc=1)
        for mode in range(1, 6):
            standalone(images, tuned=True, rtc=mode)
    run("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", "client")
    run("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", "unauthorized")
    run("truncate", "-s", "64M", "disk.img")
    run("mkfs.ext4", "-q", "-F", "-b", "4096", "disk.img")
    run("qemu-system-riscv32", "-M", "virt,dumpdtb=virt.dtb", "-m", "832M", "-smp", "4",
        "-display", "none", "-monitor", "none", "-serial", "none", "-bios", os.environ["MC_BIOS"])
    # QEMU 6.2 recreates fw-cfg even when booting an external DTB.
    if "fw-cfg@10100000" in sp.check_output(["fdtget", "-l", "virt.dtb", "/"], text=True):
        run("fdtput", "-r", "virt.dtb", "/fw-cfg@10100000")
    def put(node, key, *values, fmt="x"):
        run("fdtput", "-t", fmt, "virt.dtb", node, key, *values)
    mem = "/reserved-memory"
    node = mem + "/hp0@9c000000"
    run("fdtput", "-cp", "virt.dtb", node)
    for k in ("#address-cells", "#size-cells"):
        put(mem, k, "2")
    put(mem, "ranges")
    put(node, "compatible", "morecore,hp0-v2", fmt="s")
    put(node, "no-map")
    put(node, "reg", "0", "9c000000", "0", "1000000")
    # Exercise both banks with the same 64 MiB hole as hardware. QEMU
    # places its hand-off DTB near the top of the second bank.
    put("/memory@80000000", "reg", "0", "80000000", "0", "1c000000",
        "0", "a0000000", "0", "14000000")
    put("/chosen", "linux,initrd-start", "8e000000")
    run("ip", "link", "add", "wire0", "type", "veth", "peer", "name", "wire1")
    # Keep TCP segmentation enabled. The backend transports offload
    # metadata, including partial checksums and super-packets.
    run("ip", "link", "add", "link", "wire0", "name", "mclan0", "address",
        "02:4d:43:01:02:03", "type", "macvlan", "mode", "bridge")
    run("ip", "addr", "add", "192.0.2.1/24", "dev", "wire1")
    for port in ("wire0", "wire1", "mclan0"):
        run("ip", "link", "set", port, "up")
    Path("dhcp.conf").write_text("interface wire1\nstart 192.0.2.2\nend 192.0.2.2\n"
        "option subnet 255.255.255.0\noption router 192.0.2.1\noption dns 192.0.2.1\n"
        "max_leases 1\nlease_file leases\npidfile udhcpd.pid\n")
    Path("leases").touch()
    dhcp = sp.Popen(["busybox", "udhcpd", "-f", "dhcp.conf"])
    try:
        boot(images, True, fault="layout")
        run("e2fsck", "-fn", "disk.img", stdout=sp.DEVNULL)
        with TemporaryDirectory(dir=".") as seed:
            storage.layout(Path(seed), False)
            run("mkfs.ext4", "-q", "-F", "-b", "4096", "-L", storage.LABEL, "-d", seed, "disk.img")
        boot(images, True)
        boot(images, False)
        boot(images, False, upstream=True)
        boot(images, False, fault="interrupt")
        boot(images, False, upstream=True, fault="recover")
    finally:
        terminate(dhcp)
    print("QEMU PASS: stock and tuned standalone, RTC where fitted, tuned 25/100, upstream + module, key continuity, both RAM banks, shared memory, ext4, private and LAN SSH")


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Enable Python assertions to run the platform qualification")
    original = Path.cwd()
    with TemporaryDirectory(dir=original) as work:
        try:
            os.chdir(work)
            test()
        finally:
            os.chdir(original)
