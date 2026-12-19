#!/usr/bin/env python3
"""Create a self-contained ARM package for a timing-clean HP0 build."""
import argparse
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
from tempfile import TemporaryDirectory
import re
import zipfile

from implementation import implementation
from platform_notebook import write_notebook
from platform_source import source_inputs
from platform_inventory import verify as verify_build
from platform_archive import add
from package import binaries, digest, fdt, require, validate, validate_tree
from board_profile import pools, ram_sizes, read_board

root = Path(__file__).resolve().parents[1]


def os_version():
    match = re.search(r"^VERSION_ID=([0-9a-z.-]+)$", (root / "sw/os-release").read_text(), re.M)
    require(match is not None, "invalid MoreCore version")
    return match[1]


def check_i2c(tree, board):
    fitted = (root / "profiles" / (board["BOARD_ID"] + ".i2c.dtsi")).is_file()
    nodes = subprocess.check_output(["fdtget", "-l", tree, "/"], text=True).split()
    require(("i2c" in nodes) == fitted, "PL I2C device tree mismatch")
    if fitted:
        require(fdt(tree, "-t", "s", "/i2c", "compatible") == ["morecore,sbi-i2c"], "PL I2C bus")
    if board["BOARD_ID"] == "ac880-pro":
        require(fitted and fdt(tree, "-t", "s", "/i2c/rtc@51", "compatible") == ["nxp,pcf8563"]
                and fdt(tree, "-t", "x", "/i2c/rtc@51", "reg") == ["51"], "AC880 Pro RTC")


def supported_ram(bridge):
    """Do not give a legacy MCH2 overlay device trees it cannot address."""
    if "localparam PA=30;" in bridge and "wd<=512" in bridge:
        return ram_sizes
    require("localparam PA=29;" in bridge and "wd<=192" in bridge,
            "unsupported MCH2 memory decoder")
    return tuple(size for size in ram_sizes if size <= 192)


def console_protected(snapshot):
    """Only advertise the stress test with the producer and host framing RTL."""
    supervisor = (snapshot / "rtl/priv.sv").read_text()
    hub = (snapshot / "rtl/hub.sv").read_text()
    bridge = (snapshot / "board/bridge.sv").read_text()
    return ("tx_ready || tx_timeout" in supervisor and "tx_dropped" in supervisor and
            "debug={tx_dropped," in hub and "ch_gap,can_read,ch" in bridge)


def stage_trees(images, src, n, board, sizes, upstream=False):
    for suffix in (("-100",) if upstream else ("", "-100")):
        original = src / f"mc{n}{suffix}.dtb"
        check_i2c(original, board)
        bootargs = fdt(original, "-t", "s", "/chosen", "bootargs")
        require(f"kernelcore={int(board['LOCAL_MIB'])-4}M" in bootargs and
                (("mc_local_first" in bootargs) == (not upstream)), "Incorrect memory policy")
        node = "/reserved-memory/hp0@9c000000"
        require(fdt(original, "-t", "s", node, "compatible") == ["morecore,hp0-v2"], "HP0 ABI")
        require("no-map" in subprocess.check_output(["fdtget", "-p", original, node], text=True).split(),
                "window must be excluded from normal memory")
        require(fdt(original, "-t", "s", "/", "compatible") ==
                [board["DT_COMPAT"], "morecore,hp0-system-v2"], "board profile mismatch")
        # Ship complete, immutable FDTs. ARM needs no dtc or Python DTB editor.
        for mib in pools:
            for ram in sizes:
                dtb = images / f"mc{n}{suffix}-{mib}m-{ram}r.dtb"
                shutil.copyfile(original, dtb)
                # A single reg tuple for all banks would expose the
                # device aperture as normal RAM when the pool is <64 MiB.
                banks = [0x80000000, (int(board["LOCAL_MIB"]) + min(ram, 192)) << 20]
                if ram > 192:
                    banks.extend([0xa0000000, (ram - 192) << 20])
                for path, reg in (("/memory@80000000", banks), (node, [0x9c000000, mib << 20])):
                    subprocess.run(["fdtput", "-t", "x", dtb, path, "reg",
                                    *(f"{v:x}" for v in reg)], check=True)
                    require(fdt(dtb, "-t", "u", path, "reg") == [str(v) for v in reg],
                            "wrong physical memory range")


def stage_upstream(images, src, n, hz, board, progs, sizes):
    out = images / "upstream"
    (out / "hp0").mkdir(parents=True)
    require(b"RISCV" in (src / "Image").read_bytes()[:128], "missing upstream kernel")
    config = (src / "linux-upstream.config").read_text().splitlines()
    for field in ("SMP", "MMU", "MODULES", "32BIT", "FPU", "NO_HZ_IDLE", "IP_MULTICAST",
                  "I2C_ALGOBIT", "RTC_INTF_DEV", "RTC_DRV_PCF8563",
                  "EXT4_FS", "OVERLAY_FS", "TMPFS_XATTR", "PROC_PAGE_MONITOR", "HVC_RISCV_SBI"):
        require(f"CONFIG_{field}=y" in config, f"upstream Linux lacks {field}")
    require('CONFIG_LOCALVERSION=""' in config and "CONFIG_HZ=100" in config and
            "CONFIG_MODULE_UNLOAD=y" not in config and "CONFIG_RISCV_ISA_C=y" not in config and
            "CONFIG_NO_HZ_FULL=y" not in config, "upstream kernel options")
    for path in (src, src / "hp0"):
        validate_tree(path, n, hz, "-100", tickless=False)
    validate_tree(src, n, hz, "")
    for suffix in ("", "-100"):
        check_i2c(src / f"mc{n}{suffix}.dtb", board)
    tuned = f"mc{n}.dtb"
    require(fdt(src / tuned, "-t", "s", "/", "compatible") ==
            [board["DT_COMPAT"], "morecore,rv32-smp"], "standalone CPU profile")
    require("reserved-memory" not in subprocess.check_output(
        ["fdtget", "-l", src / tuned, "/"], text=True).split(), "standalone shared memory")
    dtb = f"mc{n}-100.dtb"
    args = fdt(src / dtb, "-t", "s", "/chosen", "bootargs")
    require(args == "earlycon=sbi console=hvc0 rdinit=/init loglevel=7 panic=0".split(),
            "unexpected standalone boot arguments")
    require("reserved-memory" not in subprocess.check_output(
        ["fdtget", "-l", src / dtb, "/"], text=True).split(), "unexpected standalone carveout")
    standalone = dict(binaries(src / "initramfs.cpio.gz"))
    for prog in ("bin/busybox", "bin/rv32m", "bin/ptecheck", "bin/schedcheck", "bin/mcfetch", "bin/mcclock",
                 "bin/hwclock", "bin/mcgemm", "bin/smpcheck", "bin/fpcheck",
                 "bin/vmcheck", "sbin/mc-poweroff", "etc/morecore-epoch", "init"):
        require(standalone[prog] == progs[prog], "standalone " + prog)
    for prog in ("sbin/mc-init", "sbin/mc-root", "sbin/mc_platform.ko", "bin/mcworker", "bin/dropbearmulti"):
        require(prog not in standalone, "standalone includes PS driver or service")
    module = (src / "mc_platform.ko").read_bytes()
    require(module[:6] == b"\x7fELF\x01\x01" and struct.unpack_from("<H", module, 18)[0] == 243 and
            b"vermagic=6.6.76 " in module, "upstream external module")
    attached = dict(binaries(src / "hp0/initramfs.cpio.gz"))
    bus = (src / "mc_i2c.ko").read_bytes()
    require(b"vermagic=6.6.76 " in bus and attached.pop("sbin/mc-i2c.ko") ==
            standalone["sbin/mc-i2c.ko"] == bus, "standalone I2C driver")
    require(attached.pop("sbin/mc_platform.ko") == module and attached == progs,
            "external driver or initramfs contents")
    for name in ("Image", "linux-upstream.config", dtb, tuned, "initramfs.cpio.gz", "hp0/initramfs.cpio.gz"):
        shutil.copyfile(src / name, out / name)
    stage_trees(out / "hp0", src / "hp0", n, board, sizes, upstream=True)


def stage_software(dst, src, n, hz, sizes=ram_sizes, directory="platform"):
    verify_build(src)
    validate(src, n, hz)
    shutil.copyfile(src / "os-build.json", dst / "os-build.json")
    board = read_board()
    (dst / "board.conf").write_text("".join(f"{k}={v}\n" for k, v in board.items()))
    write_notebook(dst / "MoreCore-OS.ipynb", directory=directory)
    images = dst / "images"
    images.mkdir()
    progs = dict(binaries(src / "initramfs.cpio.gz"))
    require(progs["bin/hwclock"].rstrip(b"\0") == b"mcclock", "hwclock link")
    for prog in ("dropbearmulti", "mcbuf", "mcworker", "mcname", "mcfetch", "mcclock", "mcgemm", "mcmem", "mcio", "rv32m", "ptecheck", "schedcheck", "busybox", "dhrystone"):
        body = progs["bin/" + prog]
        require(body == (src / prog).read_bytes(), prog)
        require(body[:6] == b"\x7fELF\x01\x01" and struct.unpack_from("<H", body, 18)[0] == 243
                and struct.unpack_from("<I", body, 36)[0] & 7 == 4, f"expected little-endian RV32 ilp32d: {prog}")
    epoch = progs["etc/morecore-epoch"].strip()
    require(epoch.isdigit() and int(epoch) < (1 << 31), "invalid image timestamp")
    require(progs["etc/os-release"] == (root / "sw/os-release").read_bytes(), "OS identity")
    for prog in ("init", "mc-init", "mc-root", "mc-dhcp", "mc-poweroff"):
        name = prog if prog == "init" else "sbin/" + prog
        require(progs[name] == (root / "sw" / prog).read_bytes(), name)
    require("# CONFIG_FEATURE_SKIP_ROOTFS is not set" in (src / "busybox.config").read_text(),
            "rootfs must be visible to df")
    for version in ("linux32-25.config", "linux32.config"):
        config = (src / version).read_text().splitlines()
        for field in ("FUTEX", "TMPFS", "TMPFS_XATTR", "OVERLAY_FS", "EXT4_FS", "INET", "IP_MULTICAST", "PROC_PAGE_MONITOR",
                      "I2C_ALGOBIT", "RTC_INTF_DEV", "RTC_DRV_PCF8563"):
            require(f"CONFIG_{field}=y" in config, f"missing {field} in {version}")
    stage_trees(images, src, n, board, sizes)
    stage_upstream(images, src / "upstream", n, hz, board, progs, sizes)
    for name in ("Image32-25", "Image32", "initramfs.cpio.gz", "hp0.bin",
                 "linux32-25.config", "linux32.config", "busybox.config"):
        shutil.copyfile(src / name, images / name.replace("Image32", "Image"))
    for name in ("platform.sh", "LanBench.ps1", "LinkStress.ps1", "shortcheck.py", "mcctl.c",
                 "guest.py", "load.py", "morecore.py", "oscheck.py", "ipcbench.py",
                 "matrixbench.py", "pagebench.py", "storage.py"):
        shutil.copyfile(root / "board" / name, dst / name)
    for name in ("retest.py", "score.py", "dhry_pair.py"):
        shutil.copyfile(root / "scripts" / name, dst / name)
    for name in ("board/platform/Makefile", "board/platform/mcservice.c", "board/platform/mcgro.h",
                 "board/platform/mcwindow.c", "board/platform/mcps.c",
                 "board/platform/libmorecore.c", "board/platform/morecore.h", "board/platform/mccompute.c",
                 "board/platform/mcverify.c", "board/platform/mcmatrix.c", "sw/mc_matmul.c",
                 "sw/mc_platform.h", "sw/mcbuf.c", "sw/mcworker.c", "sw/mcname.c", "sw/mc_platform.c",
                 "sw/mc_panel.h", "sw/mc_i2c.c", "sw/mcclock.c",
                 "sw/mc_gemm.c", "sw/mc_gemm.h", "sw/mcgemm.c", "sw/schedcheck.c", "sim/gemm_plans.c",
                 "sw/musl-gemm-thread.patch", "scripts/gemm_thread.sh", "scripts/gemm_checks.sh",
                 "scripts/env.sh", "scripts/dhry_results.py", "scripts/platform_evidence.py",
                 "scripts/qualification_replay.py", "scripts/pl_auto_results.py", "examples/pl-auto.sh",
                 "scripts/evidence.py", "scripts/score.py",
                 "examples/pl-matrix.sh", "scripts/pl_matrix_results.py", "scripts/pl_build_results.py",
                 "examples/pl-stress.sh", "scripts/pl_stress_results.py", "scripts/mc_cpio.py",
                 "sim/shortcheck_test.py", "sim/shortcheck_pause.py", "sim/qualification_replay_test.py",
                 "scripts/pl_tune_results.py", "scripts/pl_search_results.py", "scripts/pl_clients_results.py",
                 "examples/digit-search/interactive.c", "examples/digit-search/pl-clients.sh",
                 "examples/digit-search/prepare.py", "examples/digit-search/README.md",
                 "examples/digit-search/knn.c", "examples/digit-search/tile.h", "examples/digit-search/pl-search.sh",
                 "examples/board-build/install-kit.sh",
                 "examples/board-build/pl-series.sh", "examples/board-build/README.md",
                 "sw/mcmem.c", "sw/rv32m.c", "sw/ptecheck.c", "sw/mcio.c", "sw/mcfetch.c", "sw/mc_logo.h", "sw/os-release", "assets/morecore-os.svg",
                 "docs/PLATFORM.md", "docs/EMMC.md", "docs/PORTING.md", "docs/OS-RESULTS.md", "docs/BUILD.md",
                 "docs/CLOCK.md", "docs/QUICKSTART-1.1.md", "docs/QUALIFICATION-1.1.md",
                 "docs/RELEASE-1.0.md", "docs/QUALIFICATION.md",
                 "docs/measurements/hp26yz2-short.csv", "docs/hp26yz2-short.html",
                 "docs/measurements/hp26yz2-native.csv",
                 "docs/measurements/hp26yz2/os-workers.csv", "docs/measurements/hp26yz2/os-trials.csv",
                 "docs/measurements/hp26yz2/gemm.csv",
                 "docs/measurements/hp26yz2/gemm-auto-build.csv", "docs/measurements/hp26yz2/gemm-auto.csv",
                 "docs/measurements/hp26yz2/dhrystone/programs.csv",
                 *(f"docs/measurements/hp26yz2/dhrystone/{variant}/os-{table}.csv"
                   for variant in ("image", "musl", "asm", "builtin") for table in ("trials", "workers")),
                 "docs/measurements/os-workers.csv", "docs/measurements/os-trials.csv",
                 "docs/measurements/os-affine.csv", "docs/measurements/os-matrix.csv",
                 "docs/measurements/os-fma.csv", "docs/measurements/os-pages.csv",
                 "docs/measurements/os-teams.csv", "docs/measurements/os-batches.csv",
                 "docs/measurements/os-burst.csv", "docs/measurements/os-lan.csv",
                 "docs/measurements/os-irq.csv", "docs/measurements/os-poll.csv",
                 *(["docs/measurements/os-compare.csv"] if
                   (root / "docs/measurements/os-compare.csv").exists() else []),
                 "LICENSE", "LICENSES/GPL-2.0-only.txt", "NOTICE"):
        (dst / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(root / name, dst / name)
    worker = (src / "worker-kernel").read_text().strip()
    require(worker in source_inputs() and worker.startswith("sw/") and worker.endswith(".c"),
            "place releasable worker kernels under sw/")
    (dst / worker).parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(root / worker, dst / worker)
    (dst / "README.md").write_text(
        f"# MoreCore OS {os_version()}\n\n![MoreCore OS](assets/morecore-os.svg)\n\n"
        "请先阅读[安装与旧盘迁移](docs/QUICKSTART-1.1.md)和[管理与安全停止](docs/PLATFORM.md)。"
        "硬件和软件版本见 implementation.json。\n\n"
        "在 ARM 上执行 `bash platform.sh verify` 验证已解压的包。"
        "首次安装需要用户自己的 Ed25519 公钥。升级请保留原公钥和旧盘，离线完成迁移。\n\n"
        "[1.1 存储与整机复核](docs/QUALIFICATION-1.1.md) · [历史候选版实测](docs/QUALIFICATION.md) · "
        "[0.1.0 实板结果](docs/OS-RESULTS.md) · [开发和移植](docs/PORTING.md)\n\n"
        "重建和离线复测请使用同版本的 src-*.zip 源码包。\n", encoding="utf-8")
    shutil.copyfile(src / "dropbear.LICENSE", dst / "dropbear.LICENSE")
    for license_name in ("BusyBox", "musl", "Linux", "Linux-syscall-note", "Dhrystone"):
        shutil.copyfile(src / "licenses" / license_name, dst / "LICENSES" / license_name)
    (dst / "platform.sh").chmod(0o755)
    (dst / "CORES").write_text(f"{n}\n")
    (dst / "DEFAULT_HZ").write_text("25\n")


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("run")
    cli.add_argument("--name")
    cli.add_argument("--images", type=Path, default=Path(os.getenv("MC_IMAGES", root / "build/platform/images")))
    args = cli.parse_args()
    name = args.name or args.run
    require(all(re.fullmatch(r"[a-zA-Z0-9_-]+", x) for x in (name, args.run)), "invalid package name")
    report_dir = root / "reports" / args.run
    info = implementation(report_dir)
    require(info["passed"], "hardware qualification failed")
    require("mc_hp0" in (report_dir / "hierarchy.rpt").read_text(), "HP0 missing")
    board = read_board()
    captured = report_dir / "board.conf"
    if captured.exists():
        require(captured.read_bytes() == (root / "profiles" / (board["BOARD_ID"] + ".conf")).read_bytes(),
                "routed board profile mismatch")
    else:
        require(board["BOARD_ID"] == "ac880-pro" and board["GP0_BASE"] == "0x40000000" and
                board["XDC"] == "board/ac880.xdc" and board["MIG"] == "board/mig_b.prj",
                "missing routed board profile")
    bridge = root / "build" / args.run / "source/board/bridge.sv"
    pins = root / "profiles" / (board["BOARD_ID"] + ".i2c.xdc")
    captured_pins = bridge.parents[1] / "i2c.xdc"
    require(pins.is_file() == captured_pins.is_file() and
            (not pins.is_file() or captured_pins.read_bytes() == pins.read_bytes()),
            "routed I2C pins do not match the board")
    require("32'h4d434832" in bridge.read_text(), "this release requires MCH2 hardware")
    bounded_console = console_protected(bridge.parents[1])
    sizes = supported_ram(bridge.read_text())
    require(int(board["RAM_MIB"]) in sizes, "board default RAM exceeds hardware limit")
    fabric = report_dir / "fabric_irq.txt"
    if fabric.exists():
        require(fabric.read_text().strip() == "IRQ_F2P 0" and "ps_watch" in bridge.read_text() and
                ".IRQ_F2P(fabric_irq)" in bridge.with_name("top.sv").read_text(),
                "unexpected fabric IRQ routing")
    n, hz = info["harts"], info["pll_hz"]
    bit = root / "images" / (args.run + ".bit")
    args25 = fdt(args.images / f"mc{n}.dtb", "-t", "s", "/chosen", "bootargs")
    worker = (args.images / "worker-kernel").read_text().strip()
    info.update(worker=worker, run=args.run, bitstream_sha256=digest(bit), timebase=hz,
                upstream="6.6.76", default_tick=25, shared_mib=list(pools), ram_mib=list(sizes),
                board=board["BOARD_ID"], os="MoreCore OS", version=os_version(),
                bounded_console=bounded_console,
                pl_i2c=pins.is_file(), cpu_profile="standard" if (report_dir / "isa.txt").is_file()
                else "default",
                skew_tick="skew_tick=1" in args25,
                defaults=dict(pool_mib=int(board["POOL_MIB"]), ram_mib=int(board["RAM_MIB"])),
                event_irq="event_sync" in bridge.read_text(), fabric_irq=fabric.exists(),
                directory=name, rootfs="overlay", storage_image="pl-system.ext4")
    release = root / "release"
    release.mkdir(exist_ok=True)
    dest = release / name
    archive = release / (name + ".zip")
    require(not dest.exists() and not archive.exists(), "choose a new release name")
    with TemporaryDirectory(dir=release) as staging:
        tmp = Path(staging)
        stage_software(tmp, args.images, n, hz, sizes, name)
        shutil.copyfile(bit, tmp / "morecore.bit")
        (tmp / "source-inputs.json").write_text(json.dumps(source_inputs(), indent=2) + "\n")
        (tmp / "implementation.json").write_text(json.dumps(info, indent=2) + "\n")
        manifest = "".join(f"{digest(item)}  {item.relative_to(tmp).as_posix()}\n"
                           for item in sorted(tmp.rglob("*")) if item.is_file())
        (tmp / "SHA256SUMS").write_text(manifest)
        subprocess.run(["bash", "platform.sh", "verify"], cwd=tmp, check=True)
        tmp.rename(dest)
    with zipfile.ZipFile(archive, "x", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
        for item in sorted(dest.rglob("*")):
            if item.is_file():
                add(z, item.relative_to(release), item)
    print(archive, digest(archive))


if __name__ == "__main__":
    main()
