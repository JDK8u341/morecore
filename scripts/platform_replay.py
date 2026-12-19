#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Rebuild an extracted MoreCore OS source release and compare its ARM payload.

Run from the source directory, alongside the extracted, unmodified runtime
directory. FPGA IP and Vivado are not required. Check the two ZIP digests
from a trusted copy of the .sha256 file before executing release scripts.
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

from implementation import implementation
from package import digest, require
from platform_package import stage_software, supported_ram, console_protected
from platform_source import source_inputs

root = Path(__file__).resolve().parents[1]


def check_release(runtime):
    for folder in (root, runtime):
        subprocess.run(["sha256sum", "--quiet", "-c", "SHA256SUMS"], cwd=folder, check=True)
    for name in ("SHA256SUMS", "implementation.json", "source-inputs.json",
                 "os-build.json", "MoreCore-OS.ipynb"):
        require((root / "evidence" / name).read_bytes() == (runtime / name).read_bytes(),
                "runtime/source mismatch: " + name)
    meta = json.loads((runtime / "implementation.json").read_text())
    require(digest(runtime / "morecore.bit") == meta["bitstream_sha256"], "wrong bitstream")
    require(source_inputs() == json.loads((runtime / "source-inputs.json").read_text()),
            "source files differ from this release")
    result = implementation(root / "reports" / meta["run"])
    require(result["passed"] and all(meta[k] == v for k, v in result.items()),
            "hardware report differs from this release")
    irq = root / "reports" / meta["run"] / "fabric_irq.txt"
    require(meta["fabric_irq"] == irq.exists() and
            (not irq.exists() or irq.read_text().strip() == "IRQ_F2P 0"),
            "fabric IRQ report differs from this release")
    bridge = (root / "hardware-snapshot/board/bridge.sv").read_text()
    require(meta.get("bounded_console", False) == console_protected(root / "hardware-snapshot"),
            "console timeout and gap flag do not match this bitstream")
    pins = root / "profiles" / (meta["board"] + ".i2c.xdc")
    captured = root / "hardware-snapshot/i2c.xdc"
    require(meta["pl_i2c"] == pins.is_file() == captured.is_file() and
            (not pins.is_file() or captured.read_bytes() == pins.read_bytes()), "I2C pins changed")
    require((meta["cpu_profile"] == "standard") == (irq.parent / "isa.txt").is_file(),
            "CPU profile mismatch")
    require(meta["ram_mib"] == list(supported_ram(bridge)), "unsupported RAM sizes in release")
    return meta


def compare(runtime, images, meta):
    with TemporaryDirectory() as directory:
        stage = Path(directory)
        stage_software(stage, images, meta["harts"], meta["timebase"], meta["ram_mib"],
                       meta.get("directory", "platform"))
        expected = set()
        for line in (runtime / "SHA256SUMS").read_text().splitlines():
            sha, path = line.split("  ", 1)
            if path in ("implementation.json", "source-inputs.json", "morecore.bit"):
                continue
            expected.add(path)
            new = stage / path
            require(new.is_file() and digest(new) == sha, "rebuild mismatch: " + path)
        actual = {item.relative_to(stage).as_posix() for item in stage.rglob("*") if item.is_file()}
        require(expected == actual, "unexpected file set in regenerated runtime")
        print(f"PASS: {len(expected)} identical software files including "
              f"{len(list((stage/'images').rglob('*.dtb')))} DTBs, verified hardware report and bitstream")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path, help="unpacked matching runtime directory")
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--rebuild", type=Path, help="new empty workspace for a network-isolated build")
    mode.add_argument("--images", type=Path, help="only compare an existing software build")
    parser.add_argument("--qemu", action="store_true", help="also run the QEMU boot matrix after --rebuild")
    args = parser.parse_args()
    if args.qemu and not args.rebuild:
        parser.error("--qemu requires --rebuild")
    runtime = args.runtime.resolve(strict=True)
    meta = check_release(runtime)
    os.environ["MC_BOARD"] = meta["board"]
    if args.rebuild:
        work = args.rebuild.resolve()
        work.mkdir(parents=True, exist_ok=False)
        images = work / "images"
        env = dict(os.environ, MC_BUILD=str(work / "obj"), MC_IMAGES=str(images),
                   MC_MIRROR=str(root / "sources"), CORE_HZ=str(meta["timebase"]),
                   N=str(meta["harts"]), MC_KERNEL=meta["worker"],
                   MC_TICK_SKEW=str(int(meta["skew_tick"])))
        subprocess.run(["unshare", "-Urn", "bash", "scripts/platform_build.sh"],
                       cwd=root, env=env, check=True)
        if args.qemu:
            require((root/"sources/opensbi-1.6.tar.gz").is_file(), "missing OpenSBI input")
            subprocess.run(["bash", "scripts/platform_qemu.sh"], cwd=root, env=env, check=True)
    else:
        images = args.images.resolve(strict=True)
    compare(runtime, images, meta)


if __name__ == "__main__":
    main()
