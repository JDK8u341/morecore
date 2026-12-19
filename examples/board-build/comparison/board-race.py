#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Time a complete board-only Lua build, including optional PL work and delivery.

Run as the PS developer after sudo -v. Only the trusted console helper needs
elevated privileges. The Makefile and every compiler run as the developer.
"""
import argparse
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile
import time
from mcstage import Session, digest

FLAGS = "-O2 -Wall -Wextra -DLUA_COMPAT_5_3 -DLUA_USE_POSIX"
# Prefix is the Lua 5.4.8 upstream ordering. Scheduling is changed explicitly.
BIG = "lvm lparser lcode lstrlib lapi lgc ltable ldebug".split()
SMALL = "lctype lopcodes linit lzio lmem lfunc ltm ldump".split()
PLAIN = "d9affc3a6dd3bc084c7219f73f7c4e21e6524f5ee3138fa58b989d8d45e5e56a"
EDITED = "60769f760541805addb6b73104768a65b943d6dac4e51d0cbb95adec9a718283"
LUAC = "e08d41f2aebec3e6bc571302416184a900ac0a509dc35b4e064f249344c176bf"


def run_remote(session, nodes, flags, tmp, kit):
    """Send only declared sources, recover only declared objects."""
    archive = tmp / "part.tar"
    with tarfile.open(archive, "w", format=tarfile.USTAR_FORMAT) as out:
        names = [Path("Makefile")] + sorted(Path(".").glob("*.h")) + [Path(s + ".c") for s in nodes]
        for f in names:
            if not f.is_file() or f.is_symlink() or not re.fullmatch(r"[a-zA-Z0-9._]+", f.name):
                raise ValueError(f"unsafe source {f}")
            out.add(f, f.name)
    objs = " ".join(s + ".o" for s in nodes)
    # This is a private directory reserved by the caller. No PL compiler
    # state, source copy or pre-existing object is reused between runs.
    session.put(archive, "part.tar")
    output = session.run(
        f"d=$(mktemp -d ./piece.XXXXXX); "
        f"export PATH={kit}/bin:$PATH; "
        "export TMPDIR=$PWD; "
        f"(cd $d; tar -xf ../part.tar; "
        f"make -j{len(nodes)} {objs} 'CC=gcc -std=gnu99' 'CFLAGS={flags}'; "
        f"tar -cf ../objects.tar {objs}); "
        'case "$d" in ./piece.??????) rm -rf "$d";; esac', 900)
    if output.count(" -c ") != len(nodes):
        raise RuntimeError("PL compiled unexpected units: " + output[-500:])
    received = tmp / "objects.tar"
    session.get("objects.tar", received, 2 << 20)
    expected = set(objs.split())
    with tarfile.open(received, "r:") as src:
        for member in src:
            if member.name not in expected or not member.isfile() or not 1 <= member.size <= 262144:
                raise RuntimeError("PL object list mismatch")
            expected.remove(member.name)
            data = src.extractfile(member).read()
            if data[:6] != b"\177ELF\1\1":
                raise RuntimeError("PL did not return an ELF32 object")
            with Path(member.name).open("xb") as f:
                f.write(data)
    if expected:
        raise RuntimeError("missing PL objects")
    return archive.stat().st_size, received.stat().st_size


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--platform", type=Path, default=Path.home() / "morecore/platform")
    parser.add_argument("--work", required=True, help="existing private PL tmpfs workspace")
    parser.add_argument("--ps-kit", required=True, type=Path)
    parser.add_argument("--pl-kit", help="absolute path to the native kit on the PL")
    parser.add_argument("--ps-jobs", type=int, choices=range(1,5), default=2)
    parser.add_argument("--pl-files", type=int, default=0, choices=range(len(SMALL)+1))
    parser.add_argument("--edit", action="store_true", help="expect Lua 5.4 +MC after editing lbaselib.c")
    parser.add_argument("--cache", action="store_true")
    parser.add_argument("--pipe", action="store_true")
    parser.add_argument("--big-first", action="store_true")
    parser.add_argument("--ps", default="10.88.0.1")
    parser.add_argument("--pl", default="10.88.0.2")
    args = parser.parse_args()
    if os.geteuid() == 0:
        parser.error("run this benchmark from the regular PYNQ user account after sudo -v")
    if args.edit and args.pl_files:
        parser.error("the single changed unit is compiled by the PS")
    kit = args.ps_kit.resolve()
    plkit = args.pl_kit or args.work + "/tool"
    if not re.fullmatch(r"/(?:tmp|persist)/[a-zA-Z0-9./_-]+", plkit) or ".." in plkit.split("/"):
        parser.error("invalid PL kit path")
    src = sorted(p.stem for p in Path.cwd().glob("*.c"))
    if len(src) != 34 or not all(re.fullmatch(r"l[a-z0-9]+", s) for s in src):
        parser.error("run from a fresh trusted Lua 5.4.8 src directory")
    if not args.edit and (list(Path(".").glob("*.o")) or any(Path(x).exists() for x in ["liblua.a","lua","luac"])):
        parser.error("clean out the objects before a full build")
    names = SMALL[:args.pl_files]
    order = BIG if args.big_first else []
    flags = FLAGS + (" -pipe" if args.pipe else "")
    os.environ.update(MC_JOBS=str(args.ps_jobs), MC_CACHE=str(int(args.cache)))
    with tempfile.TemporaryDirectory(dir=os.environ.get("TMPDIR")) as tmpdir:
        tmp = Path(tmpdir)
        with (tmp/"run.log").open("wb") as stream:
            def spawn(targets):
                return subprocess.Popen([str(kit/"bin/mc-make"), *targets,
                                         "CC=gcc -std=gnu99", "CFLAGS="+flags, "LDFLAGS=-static",
                                         "AR=ar rcs", "RANLIB=ranlib"], stdout=stream, stderr=subprocess.STDOUT)
            def finish(job):
                if job.wait():
                    raise RuntimeError((tmp/"run.log").read_text()[-800:])
            ps_targets = [k + ".o" for k in order]
            if names:
                ps_targets += [k + ".o" for k in src if k not in names and k not in order]
            else:
                ps_targets.append("all")
            start = time.monotonic()
            job = spawn(ps_targets)
            remote = 0.0
            tx = rx = 0
            try:
                session = Session(args.platform, args.work, args.ps, args.pl)
                if names:
                    tx, rx = run_remote(session, names, flags, tmp, plkit)
                    remote = time.monotonic() - start
            finally:
                finish(job)
            if names:
                finish(spawn(["all"]))
            built = time.monotonic()
        # The same two RV32 executables are delivered and run in every configuration.
        session.deploy("lua", "lua")
        session.deploy("luac", "luac")
        ready = time.monotonic()
        output = session.run("echo 'local n=0 for i=1,1000 do n=n+i end assert(n==500500) print(_VERSION)' "
                             ">verify.lua; ./luac -o verify.luac verify.lua; ./lua verify.luac")
        ran = time.monotonic()
        log = (tmp / "run.log").read_text()
        count = log.count(" -c ")
        if count + len(names) != (1 if args.edit else 34) or log.count(" -o lua") < 2:
            raise RuntimeError("unexpected number of compiles or links")
        if output.strip() != ("Lua 5.4 +MC" if args.edit else "Lua 5.4"):
            raise RuntimeError("wrong Lua result: " + output)
        if digest("lua") != (EDITED if args.edit else PLAIN) or digest("luac") != LUAC:
            raise RuntimeError("generated programs differ from the reference toolchain")
        print(f"BOARD edit={int(args.edit)} cache={int(args.cache)} ps_jobs={args.ps_jobs} "
              f"ps_files={count} pl_files={len(names)} tx={tx} rx={rx} "
              f"pl_seconds={remote:.6f} build_s={built-start:.6f} "
              f"ready_s={ready-start:.6f} ran_s={ran-start:.6f} verified=1", flush=True)


if __name__ == "__main__":
    main()
