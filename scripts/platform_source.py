#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Export MoreCore OS sources next to an already verified local payload.

Check source hashes before export. Include upstream inputs so the guest OS
can be rebuilt offline. Never copy IP, the vendor MIG project, PS disk,
credentials, console logs, a compiled host module or the toolchain.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import zipfile

from package import digest, require
from implementation import implementation
from platform_archive import add, digest_bytes

root = Path(__file__).resolve().parents[1]
release = root / "release"
folders = ("rtl", "board", "sw", "scripts", "sim", "assets", "profiles", "docs", "LICENSES", "examples")
suffixes = set(".sv .svh .v .vh .tcl .xdc .dtsi .sh .py .c .h .S .cpp .cs .ps1 .patch .ld .md .tsv .csv .conf "
               ".svg .txt .riscv-tests".split())
other = {"sw/init", "sw/mc-dhcp", "sw/mc-init", "sw/mc-root", "sw/mc-poweroff", "sw/os-release",
         "sw/mc_defconfig", "sw/platform_defconfig", "sw/rtc_defconfig", "sw/dhry/BSD-2-Clause",
         "scripts/mc-gcc", "board/platform/Makefile", "examples/board-build/mc-make",
         "assets/short-report.html", "docs/hp26yz2-short.html",
         "assets/applications-1.0.html", "docs/hp26yz2-1.0.html", "assets/storage-1.1.html",
         "docs/measurements/hp26yz2-1.0.0/SHA256SUMS",
         "examples/board-build/inputs.sha256", "examples/board-build/native.mak"}


def source_inputs():
    names = {".gitattributes", ".gitignore", "README.md", "LICENSE", "NOTICE"}
    for folder in folders:
        for file in (root / folder).rglob("*"):
            key = file.relative_to(root).as_posix()
            if key.startswith("examples/board-build/comparison/"):
                continue
            if (not file.is_file() or file.is_symlink() or
                    (file.suffix not in suffixes and key not in other
                     and key != "examples/board-build/workload.lua")):
                continue
            if any(part.startswith(".") for part in file.relative_to(root).parts):
                continue
            require(file.resolve().is_relative_to(root), "invalid source path")
            names.add(key)
    return {name: digest(root / name) for name in sorted(names)}


def archives(build):
    for line in (root / "scripts/sources.tsv").read_text().splitlines():
        sha, filename, _, _ = line.split()
        yield sha, build / "src" / filename
    yield ("931b8ed5e8f5493951af656bf0e52164e7cc49a073f8942fabb580472680ad36",
           build / "dropbear-2026.95.tar.bz2")
    yield ("d11702103f177a2914e94eec57ce5ed820296d874f6b6525c4482e55d71a3667",
           build / "opensbi-1.6.tar.gz")


def export(name, build):
    require(re.fullmatch(r"[a-zA-Z0-9_-]+", name), "invalid package name")
    payload = release / name
    archive = release / (name + ".zip")
    subprocess.run(["bash", "platform.sh", "verify"], cwd=payload, check=True)
    info = json.loads((payload / "implementation.json").read_text())
    run = info["run"]
    require(re.fullmatch(r"[a-zA-Z0-9_-]+", run), "invalid run")
    reports = root / "reports" / run
    hw = root / "build" / run / "source"
    check = implementation(reports)
    require(check["passed"] and all(info[k] == v for k, v in check.items()),
            "implementation differs from the release")
    require(digest(root / "images" / (run + ".bit")) == digest(payload / "morecore.bit")
            == info["bitstream_sha256"], "bitstream mismatch")
    files = source_inputs()
    require(files == json.loads((payload / "source-inputs.json").read_text()),
            "source changed after packaging, create a new payload first")
    with zipfile.ZipFile(archive) as z:
        expected = {p.relative_to(release).as_posix(): p for p in payload.rglob("*") if p.is_file()}
        require(sorted(z.namelist()) == sorted(expected), "mismatched runtime zip contents")
        for member, source in expected.items():
            require(z.read(member) == source.read_bytes(), f"runtime zip differs at {member}")
    prefix = "src-" + name
    dest = release / (prefix + ".zip")
    sums = release / (name + ".sha256")
    require(not dest.exists() and not sums.exists(), "source archive already exists")
    with tempfile.TemporaryDirectory(dir=release) as tmp:
        local = Path(tmp) / dest.name
        manifest = {}

        with zipfile.ZipFile(local, "x", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
            def addfile(file, rel, sha=None, store=False):
                require(rel not in manifest and not file.is_symlink(), "invalid archive member")
                actual = digest(file)
                require(not sha or sha == actual, f"unexpected digest for {rel}")
                if rel.startswith("reports/") and rel.endswith(".rpt"):
                    # Remove developer workstation names and command paths.
                    # The timing tables and design identity are unchanged.
                    clean = re.sub(rb"^\| (?:Host|Command) +:.*\n", b"", file.read_bytes(), flags=re.M)
                    add(z, prefix + "/" + rel, clean)
                    actual = digest_bytes(clean)
                else:
                    add(z, prefix + "/" + rel, file, store=store)
                manifest[rel] = actual

            for key, sha in files.items():
                addfile(root / key, key, sha)
            for sha, file in archives(build):
                addfile(file, "sources/" + file.name, sha, True)
            for file in sorted(hw.rglob("*")):
                if file.is_file() and file.suffix in {".tcl", ".sv", ".svh", ".xdc", ".v", ".vh"}:
                    addfile(file, "hardware-snapshot/" + file.relative_to(hw).as_posix())
            for fn in ("timing.rpt", "route.rpt", "utilization.rpt", "hierarchy.rpt", "clocks.rpt",
                       "drc.rpt", "skew.rpt", "cdc.rpt", "constraints.rpt", "pll.txt", "pll_sweep.txt",
                       "board.conf", "fabric_irq.txt", "isa.txt", "resume.txt", "reference.txt"):
                if (reports / fn).is_file():
                    addfile(reports / fn, "reports/" + run + "/" + fn)
            for fn in ("implementation.json", "SHA256SUMS", "source-inputs.json", "os-build.json", "MoreCore-OS.ipynb"):
                addfile(payload / fn, "evidence/" + fn)
            data = (f"MoreCore OS {info['version']}  {name}\n"
                    f"MC_BOARD={info['board']}\nN={info['harts']}\nCORE_HZ={info['timebase']}\n"
                    f"DEFAULT_HZ={info['default_tick']}\nMC_KERNEL={info['worker']}\n"
                    f"MC_TICK_SKEW={int(info['skew_tick'])}\nVivado run {run}\n"
                    f"Bitstream SHA256 {info['bitstream_sha256']}\n"
                    "See docs/PLATFORM.md and docs/PORTING.md. Upstream archives are under sources/.\n"
                    "hardware-snapshot/ contains the exact captured hardware inputs except vendor IP.\n"
                    "Use a fresh MC_BUILD and import the MIG project separately for Vivado.\n").encode()
            add(z, prefix + "/BUILD.txt", data)
            manifest["BUILD.txt"] = digest_bytes(data)
            content = "".join(f"{manifest[k]}  {k}\n" for k in sorted(manifest))
            add(z, prefix + "/SHA256SUMS", content.encode())
        with zipfile.ZipFile(local) as z:
            require(z.testzip() is None, "source zip damaged")
        local.rename(dest)
    sums.write_text("".join(f"{digest(a)}  {a.name}\n" for a in (archive, dest)))
    print(sums.read_text(), end="")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("name")
    cli.add_argument("--build", type=Path,
                     default=Path(os.environ.get("MC_BUILD", Path.home() / "mc-platform")))
    args = cli.parse_args()
    export(args.name, args.build)
