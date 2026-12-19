#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Bind the PL software inputs to the exact images from a successful build."""
import argparse
import json
import os
from pathlib import Path
from board_profile import read_board
from package import digest, require
from platform_source import source_inputs

# Device trees are regenerated at the routed clock and independently
# checked by package.validate_tree. They are not embedded in the kernel.
outputs = ("Image32 Image32-25 linux32.config linux32-25.config busybox busybox.config "
           "dropbearmulti dropbear.LICENSE mcworker worker-kernel mcname mcfetch mcio "
           "mcmem mcbuf mcclock mcgemm dhrystone rv32m ptecheck schedcheck initramfs.cpio.gz hp0.bin "
           "upstream/Image upstream/linux-upstream.config upstream/mc_platform.ko upstream/mc_i2c.ko "
           "upstream/initramfs.cpio.gz upstream/hp0/initramfs.cpio.gz").split()
steps = set(("scripts/" + name) for name in
            ("env.sh fetch.sh musl.sh mc-gcc sources.tsv platform_build.sh dropbear.sh "
             "busybox.sh bench.sh checks.sh kernel.sh upstream.sh images.py board_profile.py hp0_test.sh "
             "gemm_thread.sh").split())


def inputs():
    profile = "profiles/" + read_board()["BOARD_ID"] + "."
    return {k: sha for k, sha in source_inputs().items()
            if k.startswith(("sw/", profile)) or k in steps}


def snapshot(images):
    return dict(inputs=inputs(), products={k: digest(images / k) for k in outputs})


def verify(images):
    record = json.loads((images / "os-build.json").read_text())
    require(record == snapshot(images), "PL build inputs or images changed. Run platform_build.sh first.")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("action", choices=("begin", "finish", "verify"))
    args = cli.parse_args()
    path = Path(os.environ["MC_IMAGES"])
    start = path / ".os-build-start"
    receipt = path / "os-build.json"
    if args.action == "begin":
        receipt.unlink(missing_ok=True)
        start.write_text(json.dumps(inputs()))
    elif args.action == "finish":
        result = snapshot(path)
        require(result["inputs"] == json.loads(start.read_text()), "sources changed during build")
        receipt.write_text(json.dumps(result, indent=2) + "\n")
        start.unlink()
    else:
        verify(path)
