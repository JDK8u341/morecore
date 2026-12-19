#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Build an optional RAM-only ARM probe from a known AC850-CORE PYNQ FIT.

The original PYNQ kernel and factory board files are never distributed.
This tool reads image.ub and the static probe, then creates a new FIT in
the requested output directory. It never installs or selects a boot image.
"""
import argparse
import ctypes as c
import ctypes.util
import gzip
import hashlib
import os
from pathlib import Path
import struct
import subprocess
from tempfile import TemporaryDirectory

PYNQ = "0939f1615e148302d2232a8943df0ac4299262953c944151d33904c4f5c97773"
BOOT = "0a5f4e0fdb15ff4992ddf1804641e97c5abd437ab642003db85865cfb8801a1b"
SD = "/amba/mmc@e0100000"
ARGS = "console=ttyPS0,115200 earlycon rdinit=/init ro clk_ignore_unused panic=0"
FIT = """/dts-v1/;
/ {
    description = "AC880 Pro AC850-CORE read-only eMMC probe";
    #address-cells = <1>;
    images {
        kernel {
            description = "PYNQ ARM kernel";
            data = /incbin/("zImage");
            type = "kernel";
            arch = "arm";
            os = "linux";
            compression = "none";
            load = <0x80000>;
            entry = <0x80000>;
            hash { algo = "sha256"; };
        };
        fdt {
            description = "AC850-CORE four-bit MMC";
            data = /incbin/("probe.dtb");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash { algo = "sha256"; };
        };
        ramdisk {
            description = "Read-only PID 1";
            data = /incbin/("ramdisk.gz");
            type = "ramdisk";
            arch = "arm";
            os = "linux";
            compression = "none";
            hash { algo = "sha256"; };
        };
    };
    configurations {
        default = "probe";
        probe {
            description = "RAM probe, no disk root";
            kernel = "kernel";
            fdt = "fdt";
            ramdisk = "ramdisk";
        };
    };
};
"""


def require(value, message):
    if not value:
        raise ValueError(message)


def prop(blob, node, key):
    lib = c.CDLL(ctypes.util.find_library("fdt") or "libfdt.so.1")
    lib.fdt_getprop.restype = c.c_void_p
    require(len(blob) > 40 and not lib.fdt_check_header(blob) and
            struct.unpack_from(">I", blob, 4)[0] <= len(blob), "bad FIT")
    index = lib.fdt_path_offset(blob, node.encode())
    require(index >= 0, "missing node " + node)
    n = c.c_int()
    ptr = lib.fdt_getprop(blob, index, key.encode(), c.byref(n))
    require(ptr and 0 <= n.value <= len(blob), node + "/" + key)
    return c.string_at(ptr, n.value)


def ramdisk(program):
    # Minimal newc including the console needed by PID 1 before mounting devtmpfs.
    data = bytearray()

    def entry(name, mode, payload=b"", rdev=(0, 0)):
        name = name.encode() + b"\0"
        fields = (len(data) + 1, mode, 0, 0, 1, 1, len(payload), 0, 0, *rdev, len(name), 0)
        data.extend(("070701" + "".join(f"{n:08x}" for n in fields)).encode())
        data.extend(name)
        data.extend(b"\0" * (-len(data) % 4))
        data.extend(payload)
        data.extend(b"\0" * (-len(data) % 4))

    for name in ("dev", "proc", "sys"):
        entry(name, 0o40755)
    entry("dev/console", 0o20600, rdev=(5, 1))
    entry("init", 0o100755, program)
    entry("TRAILER!!!", 0)
    data.extend(b"\0" * (-len(data) % 512))
    return gzip.compress(data, mtime=0)


def jtag(path, boot):
    # Use only the initialization code of the exact board booted by PYNQ.
    b = boot.read_bytes()
    require(hashlib.sha256(b).hexdigest() == BOOT, "unknown BOOT.BIN")
    size, _, _, load, entry, offset = struct.unpack_from("<6I", b, 0xc80)
    fsbl = b[offset*4:(offset+size)*4]
    require((load, entry, len(fsbl)) == (0, 0, 98312) and
            fsbl[0xe5c4:0xe5d4] == bytes.fromhex("104f01ee6ff07ff502f020e3fdffffea"),
            "unrecognized FSBL JTAG handoff")
    (path / "fsbl.bin").write_bytes(fsbl)
    dtb = path / "jtag.dtb"
    dtb.write_bytes((path / "probe.dtb").read_bytes())
    start = 0x09800000
    for key, addr in (("start", start), ("end", start + (path/"ramdisk.gz").stat().st_size)):
        subprocess.run(["fdtput", "-t", "x", dtb, "/chosen", "linux,initrd-" + key,
                        f"{addr:x}"], check=True)
    # ARMv7 boot ABI. Disable interrupts, r0=0, r1=~0, r2=DTB. Enter zImage.
    trampoline = (0xf10c00c0, 0xe3a00000, 0xe3e01000, 0xe3a02409, 0xe51ff004, 0x04000000)
    (path / "arm-start.bin").write_bytes(struct.pack("<6I", *trampoline))
    names = ("fsbl.bin", "arm-start.bin", "zImage", "jtag.dtb", "ramdisk.gz")
    (path / "JTAG.SHA256").write_text("".join(
        f"{hashlib.sha256((path / name).read_bytes()).hexdigest()}  {name}\n" for name in names))


def build(pynq, init, out, boot=None, inventory=False):
    original, prog = pynq.read_bytes(), init.read_bytes()
    require(hashlib.sha256(original).hexdigest() == PYNQ,
            "unrecognized PYNQ image.ub. Review its board and boot configuration first")
    require(prog[:6] == b"\x7fELF\x01\x01" and struct.unpack_from("<H", prog, 18)[0] == 40,
            "expected an ARM little-endian ELF executable")
    off = struct.unpack_from("<I", prog, 28)[0]
    stride, count = struct.unpack_from("<2H", prog, 42)
    require(count and stride == 32 and all(struct.unpack_from("<I", prog, off + i*stride)[0]
            != 3 for i in range(count)), "build probe.c with -static")
    marker = b"MC EMMC INVENTORY " if inventory else b"MC EMMC PROBE "
    require(marker+b"PASS" in prog and marker+b"INCOMPLETE" in prog,
            "unexpected ARM /init")
    require(not out.exists() and not out.is_symlink(), "select a new output directory")
    with TemporaryDirectory(dir=out.parent) as tmp:
        path = Path(tmp)
        for source, dst in (("kernel@0", "zImage"), ("fdt@0", "probe.dtb")):
            node = "/images/" + source
            data = prop(original, node, "data")
            require(hashlib.sha1(data).digest() == prop(original, node + "/hash@1", "value"),
                    "PYNQ FIT data mismatch")
            (path / dst).write_bytes(data)
        dtb = path / "probe.dtb"
        require(prop(data, SD, "compatible") == b"arasan,sdhci-8.9a\0" and
                prop(data, "/aliases", "serial0") == b"/amba/serial@e0001000\0",
                "unexpected SDIO or serial controller")

        def put(node, key, *values, fmt="s"):
            subprocess.run(["fdtput", "-t", fmt, dtb, node, key, *values], check=True)

        # Only the maintenance DT changes. Do not reassign pins or enable SDIO1.
        put("/chosen", "bootargs", ARGS)
        for name in ("non-removable", "no-sd", "no-sdio", "no-1-8-v"):
            put(SD, name)
        put(SD, "bus-width", "4", fmt="u")
        put(SD, "max-frequency", "25000000", fmt="u")
        require(prop(dtb.read_bytes(), "/chosen", "bootargs") == ARGS.encode()+b"\0" and
                all(prop(dtb.read_bytes(), SD, name) == b"" for name in
                    ("non-removable", "no-sd", "no-sdio", "no-1-8-v")), "MMC DT settings")
        (path / "ramdisk.gz").write_bytes(ramdisk(prog))
        (path / "probe.its").write_text(FIT.replace("read-only eMMC probe",
            "read-only eMMC inventory") if inventory else FIT)
        filename = "MCINV.ITB" if inventory else "MCRO.ITB"
        env = dict(os.environ, SOURCE_DATE_EPOCH=os.environ.get("SOURCE_DATE_EPOCH", "1797379200"))
        subprocess.run(["mkimage", "-f", "probe.its", filename], cwd=path, env=env, check=True)
        image = (path / filename).read_bytes()
        require(len(image) < 16 << 20, "unexpectedly large RAM probe")
        for source, dst in (("kernel", "zImage"), ("fdt", "probe.dtb"), ("ramdisk", "ramdisk.gz")):
            node = "/images/" + source
            data = prop(image, node, "data")
            require(data == (path / dst).read_bytes() and
                    hashlib.sha256(data).digest() == prop(image, node + "/hash", "value"),
                    "FIT round trip mismatch")
        (path / "SHA256SUMS").write_text(hashlib.sha256(image).hexdigest() + "  " + filename + "\n")
        if boot:
            jtag(path, boot)
        path.rename(out)


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__)
    for arg in ("pynq", "init", "out"):
        ap.add_argument(arg, type=Path)
    ap.add_argument("--boot-bin", type=Path, help="also prepare volatile JTAG files")
    ap.add_argument("--inventory", action="store_true", help="second stage with read-only mounts")
    args = ap.parse_args()
    build(args.pynq, args.init, args.out, args.boot_bin, args.inventory)
