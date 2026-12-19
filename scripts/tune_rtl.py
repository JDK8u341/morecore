#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Verify the MoreCore GCC scheduling assumptions on a single active RTL hart."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory

root = Path(__file__).resolve().parents[1]


def audit(output):
    samples = re.findall(r"^([a-z0-9_]+) ([a-f0-9]{8})$", output, re.M)
    if len(samples) != len(output.strip().splitlines()) or len(dict(samples)) != len(samples):
        raise ValueError("unexpected calibration output")
    # 16 repetitions per loop body and 16 extra loop trips. Subtract the
    # 16 loop decrements and branches. The branch predictor, scoreboard
    # across a back-edge and I-cache boundary effects leave a small residue.
    times = {key: (int(value, 16)-32)/256 for key, value in samples}
    expected = dict(alu=1, shift_dep=3, shift_ind=1, mul_dep=3, mul_ind=1,
                    mulh_dep=3, load_ind=1, load_use=4, load_gap1=4, load_gap2=4,
                    store_use=3, div_small=13, div_large=45, div_rem=90, div_mul=49,
                    fmove=31, fload=45, fadd=40, fmul=35, fmadd=40, fdiv=62,
                    fdiv_d=91, fsqrt=62, fsqrt_d=91)
    if set(expected) != set(times):
        raise ValueError("incomplete or unknown calibration program")
    for key, target in expected.items():
        print(f"{key:12s} cycles_per_sequence={times[key]:.3f} model={target}")
        if abs(times[key]-target) > 0.25:
            raise ValueError(f"{key} changed, reevaluate scheduler assumptions")
    return times


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("model", type=Path, help="path to the standard Vmc_soc RTL executable")
    p.add_argument("--prefix", default=os.environ.get("CROSS_COMPILE", "riscv32-linux-musl-"))
    args = p.parse_args()
    exe = args.model.resolve(strict=True)
    print("RTL sha256", hashlib.sha256(exe.read_bytes()).hexdigest())
    with TemporaryDirectory() as work:
        image = Path(work)/"tune.bin"
        elf = image.with_suffix(".elf")
        subprocess.run([args.prefix+"gcc", "-static", "-ffreestanding", "-nostdlib",
                        "-march=rv32imafd_zicsr_zifencei", "-mabi=ilp32d",
                        "-Wl,--build-id=none,-T,sw/bare.ld", "sim/tune.S", "-o", elf],
                       cwd=root, check=True)
        subprocess.run([args.prefix+"objcopy", "-O", "binary", elf, image], check=True)
        print("program sha256", hashlib.sha256(image.read_bytes()).hexdigest())
        env = dict(os.environ, ENTRY="0x80000000", CYCLES="1500000", LATENCY="10",
                   LATENCY_SPREAD="0", LATENCY_SEED="1")
        result = subprocess.run([exe, "0x80000000:"+str(image)], env=env, check=True,
                                text=True, capture_output=True, timeout=180)
        if not re.search(r"^t=\d+ .* online=0001 ", result.stderr, re.M):
            raise ValueError("expected only hart 0 online")
        print(result.stderr.splitlines()[-1])
        audit(result.stdout)
    print("MoreCore scheduler calibration PASS")


if __name__ == "__main__":
    main()
