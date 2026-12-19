#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check that the Vivado Tcl and Linux Python profile readers agree."""
import argparse
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

repo = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(repo / "scripts"))
import board_profile


def cases():
    base = board_profile.read_board("ac880-pro")
    yield True, base, ""
    alternate = dict(base, BOARD_ID="lab-zynq", GP0_BASE="0x43c02000", PS_NIC="enp1s0",
                     POOL_MIB="2", RAM_MIB="0", DISK_MIB="64", XDC="profiles/lab.xdc")
    yield True, alternate, ""
    for size in (256, 320, 384, 448, 512):
        yield True, dict(alternate, RAM_MIB=str(size)), ""
    yield False, dict(alternate, RAM_MIB="513"), ""
    yield True, dict(alternate, DISK_MIB="16384", POOL_MIB="64"), ""
    for key, value in (("BOARD_ID", "-invalid"), ("RAM_MIB", "8"), ("POOL_MIB", "0"),
                       ("RAM_MIB", "0_32"), ("RAM_MIB", "0192"), ("POOL_MIB", "024"),
                       ("DISK_MIB", "63"), ("DISK_MIB", "16385"), ("CLOCK_HZ", "100000000"),
                       ("LOCAL_MIB", "512"), ("GP0_BASE", "0x40001000"),
                       ("GP0_BASE", "0x80000000"), ("PS_NIC", "lan/0"),
                       ("PYNQ_PYTHON", "relative/bin"), ("MIG", "/dev/null"),
                       ("XDC", "board/../my.xdc"), ("PYNQ_PYTHON", "/bin/../python")):
        yield False, dict(alternate, **{key: value}), ""
    yield False, alternate, "RAM_MIB=192"
    yield False, alternate, "UNKNOWN=0"
    yield False, {k: v for k, v in alternate.items() if k != "PS_NIC"}, ""


def check(tclsh):
    test_cases = list(cases())
    with TemporaryDirectory() as tmp:
        root = Path(tmp)
        board_profile.root = root
        (root / "profiles").mkdir()
        runner = root / "try.tcl"
        runner.write_text('set root [pwd]\nsource [lindex $argv 0]\n'
                          'foreach k [lsort [array names bsp]] {puts "$k=$bsp($k)"}\n')
        for keep, values, extra in test_cases:
            name = values["BOARD_ID"]
            profile = root / "profiles" / (name + ".conf")
            profile.write_text("".join(f"{k}={v}\n" for k, v in values.items()) + extra + "\n")
            try:
                py_result = board_profile.read_board(name)
            except ValueError:
                py_result = None
            tcl = subprocess.run([tclsh, runner, repo / "board/profile.tcl"], text=True,
                                 cwd=root, env=dict(os.environ, MC_BOARD=name), capture_output=True)
            tcl_result = None if tcl.returncode else dict(
                line.split("=", 1) for line in tcl.stdout.splitlines())
            if py_result != tcl_result or py_result != (values if keep else None):
                raise RuntimeError(f"{profile.read_text()}\nPython={py_result}\nTcl={tcl_result} {tcl.stderr}")
    print(f"Board profiles PASS: {len(test_cases)} fixtures, Python and Tcl agree")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tclsh", default="tclsh")
    check(parser.parse_args().tclsh)
