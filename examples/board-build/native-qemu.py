#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exercise the actual native kit on a disposable RV32 Linux system.
The additional cpio archive is a QEMU-only transport, never an FPGA initrd.
"""
import argparse
from pathlib import Path
import subprocess as sp
import tempfile
import shutil
import time
import hashlib
import gzip

def wait(proc, log, needle, timeout):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if needle in log.read_bytes():
            return
        if proc.poll() is not None:
            break
        time.sleep(0.25)
    raise RuntimeError(f"missing guest marker {needle!r}")

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("images", type=Path)
    parser.add_argument("bios", type=Path)
    parser.add_argument("kit", type=Path)
    parser.add_argument("log", type=Path)
    parser.add_argument("--lua", type=Path, help="Lua 5.4.8 source archive for a complete cached build")
    parser.add_argument("--series", action="store_true", help="exercise a fresh uncached build instead")
    parser.add_argument("--install", action="store_true",
                        help="also test the PL installer on a disposable, bound /persist")
    parser.add_argument("--cores", type=int, default=4, choices=range(1,33))
    args = parser.parse_args()
    if args.series and not args.lua:
        parser.error("--series requires --lua")
    base = args.images / "upstream/initramfs.cpio.gz"
    log = args.log.resolve()
    name = args.kit.name.removesuffix(".tar.gz")
    if name not in {f"morecore-native-{lang}-14.3.0{suffix}" for lang in ("c", "cxx")
                    for suffix in ("", "-pgo", "-tune")}:
        parser.error("unrecognized kit")
    sha = hashlib.sha256(args.kit.read_bytes()).hexdigest()
    if args.kit.with_name(args.kit.name + ".sha256").read_text().split() != [sha, args.kit.name]:
        raise RuntimeError("kit checksum failed")
    with tempfile.TemporaryDirectory() as work:
        where = Path(work)
        initrd = where/"guest.cpio"
        shutil.copyfile(args.kit, where/"kit.tar.gz")
        files = ["kit.tar.gz"]
        if args.install:
            shutil.copyfile(Path(__file__).with_name("install-kit.sh"), where/"install-kit.sh")
            files.append("install-kit.sh")
        if args.lua:
            if hashlib.sha256(args.lua.read_bytes()).hexdigest() != "4f18ddae154e793e46eeab727c59ef1c0c0c2b744e7b94219710d76f530629ae":
                raise RuntimeError("Lua checksum failed")
            shutil.copyfile(args.lua, where/"lua.tar.gz")
            files.append("lua.tar.gz")
        # Concatenate two aligned uncompressed newc archives for the test guest.
        with initrd.open("wb") as stream:
            stream.write(gzip.decompress(base.read_bytes()))
            stream.write(bytes(-stream.tell() % 4))
            sp.run(["cpio","--quiet","-o","-H","newc","--owner=0:0"], cwd=where, check=True,
                   input=("\n".join(files)+"\n").encode(), stdout=stream)
        with log.open("wb") as console:
            proc = sp.Popen(["qemu-system-riscv32", "-M", "virt", "-m", "640M",
                "-smp", str(args.cores), "-bios", args.bios, "-kernel", args.images/"Image32-25",
                "-initrd", initrd, "-append", "earlycon=sbi console=ttyS0 rdinit=/init panic=-1",
                "-nic", "none", "-nographic", "-monitor", "none", "-no-reboot"],
                stdin=sp.PIPE, stdout=console, stderr=sp.STDOUT)
            try:
                wait(proc, log, b"MoreCore Linux ready", 150)
                cmd = "test ! -e /dev/mcshm && test ! -e /dev/mcd0 && "
                if args.install:
                    cmd += ("mkdir -p /persist && mount -t tmpfs -o size=310m tmpfs /persist && "
                            "mkdir /persist/root && mount -o bind /persist/root /root && "
                            f"mv /kit.tar.gz /{name}.tar.gz && "
                            f"sh /install-kit.sh /{name}.tar.gz && "
                            f"! sh /install-kit.sh /{name}.tar.gz && "
                            f"cd /persist/{name} && mount -o bind /persist /mnt && ")
                else:
                    cmd += ("mount -t tmpfs -o size=310m tmpfs /mnt && cd /mnt && "
                            f"tar xzf /kit.tar.gz && cd {name} && ")
                cmd += ("sha256sum -c SHA256SUMS >/dev/null && "
                        "export PATH=$PWD/bin:$PATH && mc-smoke $PWD /mnt/check")
                if name.endswith("-tune"):
                    cmd += " && mc-tune-test $PWD /mnt/test-tune"
                if args.series:
                    cmd += " && pl-series.sh $PWD /lua.tar.gz /mnt/series 4 1 order"
                elif args.lua:
                    cmd += " && tar xzf /lua.tar.gz -C /mnt && pl-lua.sh $PWD 4 O2 order cold /mnt/lua-5.4.8/src"
                proc.stdin.write(("\n" + cmd + " && echo KIT-OK-$((5+6)) || echo KIT-FAIL-$((5+6)); echo KIT-FINISHED-$((5+6))\n").encode())
                proc.stdin.flush()
                wait(proc, log, b"KIT-FINISHED-11", 1800)
                data = log.read_bytes()
                if b"KIT-OK-11" not in data or b"KIT-FAIL-11" in data or b"C 42" not in data:
                    raise RuntimeError("native kit checks failed")
                if "cxx" in name and b"C++ 42" not in data:
                    raise RuntimeError("missing C++ output")
                if name.endswith("-tune") and b"MoreCore GCC PASS" not in data:
                    raise RuntimeError("missing tune regression output")
                if args.lua and b"PL_LUA PASS" not in data:
                    raise RuntimeError("native Lua build failed")
                if args.series and b"SERIES PASS runs=1" not in data:
                    raise RuntimeError("uncached series failed")
                if args.install and (b"Verified " not in data or b"Already exists:" not in data):
                    raise RuntimeError("missing installation or duplicate rejection")
                proc.stdin.write(b"cd / && umount /mnt && mc-poweroff\n" if args.install
                                 else b"cd / && mc-poweroff\n")
                proc.stdin.flush()
                if proc.wait(timeout=45) != 0:
                    raise RuntimeError("guest shutdown failed")
                print("RV32 native toolchain PASS", sha, args.cores, "CPUs", "Lua" if args.lua else "")
            except BaseException:
                print(log.read_text(errors="replace")[-2600:])
                raise
            finally:
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=4)
                    except sp.TimeoutExpired:
                        proc.kill()
                        proc.wait()

if __name__ == "__main__":
    main()
