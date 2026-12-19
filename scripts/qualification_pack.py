#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Package offline timing tables and tests without logs, addresses or board images."""
import argparse
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
import re
import zipfile

from platform_archive import add, digest_bytes
from qualification_replay import replay
from score import check

ROOT = Path(__file__).resolve().parents[1]
NAME = "morecore-qualification-hp26yz2"
FILES = """
LICENSE NOTICE LICENSES/GPL-2.0-only.txt LICENSES/musl.txt assets/morecore-os.svg assets/short-report.html
board/LinkStress.ps1 board/LanBench.ps1 board/shortcheck.py
examples/pl-stress.sh examples/pl-matrix.sh examples/pl-auto.sh examples/board-build/README.md
examples/board-build/pl-series.sh examples/digit-search/README.md
docs/hp26yz2-short.html docs/SCALING.md docs/RESULTS.md docs/QUALIFICATION.md docs/RELEASE-1.0.md
docs/OS-RESULTS.md docs/BUILD.md docs/CLOCK.md docs/EMMC.md docs/PORTING.md docs/PLATFORM.md
scripts/mc_cpio.py scripts/pl_short_report.py scripts/platform_evidence.py scripts/implementation.py
scripts/evidence.py scripts/score.py scripts/gemm_checks.sh scripts/gemm_thread.sh
scripts/clock_report.py scripts/env.sh scripts/bench.sh scripts/mc-gcc scripts/platform_archive.py
scripts/dhry_check.sh scripts/dhry_pair.py scripts/dhry_results.py scripts/string_test.sh
scripts/qualification_replay.py scripts/qualification_pack.py
sim/gemm_plans.c sim/pl_build_audit.py sim/shortcheck_test.py sim/shortcheck_pause.py
sim/qualification_replay_test.py sim/string_check.c rtl/core.sv sim/probe_tb.sv
sw/handoff.c sw/probes.S sw/barrier.h sw/mc_gemm.c sw/mc_gemm.h sw/mcgemm.c sw/mc_panel.h
sw/musl-gemm-thread.patch sw/dhry/BSD-2-Clause
""".split()
README = """# MoreCore OS 实板记录与复核工具

本附件记录 AC880 Pro 上的 hp26yz2 和 0.2.0-rc1。矩阵新程序在该系统上另行加载，每份计时表都保留对应程序摘要。附件中有下一版的应用源码和说明，完整系统的状态请以匹配的交付清单和验收记录为准。

## 查看和复算

- 查看[实板记录](docs/QUALIFICATION.md)、[1.0 验收顺序](docs/RELEASE-1.0.md)与[逐轮用时](docs/hp26yz2-short.html)。无需联网或占用板卡。
- 在解压目录用 Python 3.10 或更新版本执行 `python3 -B scripts/qualification_replay.py`。Windows 可用 `py -3 -B scripts/qualification_replay.py`。
- 复算覆盖 Dhrystone 的四组编译设置、两版矩阵程序、自动线程数、原生编译、分段压力与正常重启。运行 `python3 -B sim/qualification_replay_test.py` 可检查漏项、无效计时和混合版本的拒绝行为。
- 原始日志含主机与会话信息，附件只携带公开计时表和程序摘要。完整实板验收需要原始日志与原运行包。长期连续运行属于可选补充。

## 使用范围

先从可信渠道核对 ZIP 摘要。在 Linux 或 WSL 上执行 `sha256sum -c SHA256SUMS` 可检查解压完整性。附件内的源码供审阅和复测参考。构建系统或编译器需要配套的源码包。请独立解压，保留原安装和校验清单。
"""


def collect():
    paths = set(FILES)
    for folder, pattern in (("docs/measurements", "**/*.csv"), ("scripts", "pl_*results.py"),
                            ("sw/dhry", "*")):
        for path in (ROOT/folder).glob(pattern):
            if path.suffix in {".csv", ".py", ".h", ".c", ".ld", ".S"}:
                paths.add(path.relative_to(ROOT).as_posix())
    files = {"README.md": README.encode()}
    for name in sorted(paths):
        path = ROOT/name
        check(not path.is_symlink() and path.resolve().is_relative_to(ROOT), f"unexpected input {name}")
        files[name] = path.read_bytes()
    for name, blob in files.items():
        if not name.endswith(".md"):
            continue
        for link in re.findall(r"\]\(([^)]+)\)", blob.decode()):
            target = link.split("#", 1)[0]
            if target and "://" not in target:
                key = (ROOT/name).parent.joinpath(target).resolve().relative_to(ROOT).as_posix()
                check(key in files, f"unresolved reference {name} -> {key}")
    files["SHA256SUMS"] = "".join(digest_bytes(data)+"  "+name+"\n"
                                  for name, data in sorted(files.items())).encode()
    return files


def package(directory):
    archive = directory/(NAME+".zip")
    sums = archive.with_suffix(".sha256")
    check(not archive.exists() and not sums.exists(), "choose a new output directory")
    with redirect_stdout(StringIO()):
        replay(ROOT/"docs/measurements")
    files = collect()
    directory.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(archive, "x", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as out:
        for key, data in sorted(files.items()):
            add(out, NAME+"/"+key, data)
    with zipfile.ZipFile(archive) as z:
        check(z.testzip() is None and len(z.namelist()) == len(files), "archive integrity")
        for key, data in files.items():
            check(z.read(NAME+"/"+key) == data, key)
    digest = digest_bytes(archive.read_bytes())
    with sums.open("x", encoding="ascii", newline="\n") as out:
        out.write(digest+"  "+archive.name+"\n")
    print(f"{archive} {len(files)} files SHA256 {digest}")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("directory", type=Path)
    package(cli.parse_args().directory)
