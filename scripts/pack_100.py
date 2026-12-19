#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Build and inspect a portable AC880 Pro kit from pinned release archives."""
import argparse
from contextlib import redirect_stdout
from hashlib import sha256
from io import StringIO
import json
from pathlib import Path, PurePosixPath
import re
import sys
from tempfile import TemporaryDirectory
from zipfile import ZipFile

from platform_archive import add, digest_bytes
from platform_notebook import write_notebook
from qualification_pack import FILES
from release_100 import (ARCHIVES, BOOK_SHA, BUNDLE, MANIFEST, MEASUREMENTS, NATIVE, NOTEBOOK,
                         REPORT, RUNTIME, VERSION, digest)
from replay_100 import BASE, replay
from score import check


ROOT = Path(__file__).resolve().parents[1]
REPORT_DOC = "docs/QUALIFICATION-1.0.md"
VIEW = "docs/hp26yz2-1.0.html"
EXTRAS = """
scripts/release_100.py scripts/pack_100.py scripts/capture_100.py scripts/replay_100.py
scripts/platform_notebook.py scripts/Verify.ps1 sim/replay_100_test.py examples/clock-offset.c
assets/applications-1.0.html scripts/report_100.py sim/clock_sample_test.py scripts/verify_100.py
scripts/handoff_100.py sim/handoff_100_test.py
sw/mc_platform.h sw/mcclock.c sw/init sim/clock_host.c sim/clock_boot.c sw/mc_logo.h scripts/brand.py
examples/board-build/activate.sh examples/board-build/install-kit.sh
examples/digit-search/interactive.c examples/digit-search/pl-clients.sh
examples/digit-search/knn.c examples/digit-search/tile.h examples/digit-search/prepare.py
examples/digit-search/pl-search.sh docs/QUICKSTART-1.0.md board/oscheck.py
""".split()
INTRO = """# MoreCore OS 1.0.0 实板验收附件

查看 [1.0.0 实测与范围](docs/QUALIFICATION-1.0.md)、[逐轮图表](docs/hp26yz2-1.0.html) 和 [使用说明](docs/QUICKSTART-1.0.md)。

在当前目录用 Python 3.10 以上运行 `python3 -B scripts/replay_100.py`，Windows 也可用 `py -3 -B scripts/replay_100.py`。运行 `python3 -B sim/replay_100_test.py` 检查错误记录的拒绝行为。上述操作都在电脑本地完成。计时表与版本摘要用于检查公开结果的一致性。完整验收另需原始日志、板上程序和同版运行包。

解压完整交付后，可运行 `python3 -B scripts/verify_100.py /path/to/MoreCore-OS-1.0.0-AC880-Pro` 核对运行包、源码以及两套原生编译器和对应源码。此命令只读取文件。单独复算 1.0.0 的计时数据无需这些归档。

历史记录集中在 `docs/QUALIFICATION.md`、`docs/OS-RESULTS.md` 和 `docs/measurements` 的其他子目录中。历史核验脚本 `scripts/qualification_replay.py` 仍只复算 rc1。各版本不混合计分。附件不包含实板局域网地址、登录密钥、用户盘或原始会话记录。软件复建请使用完整交付中的对应源码包。
"""


def notebook():
    with TemporaryDirectory() as td:
        src = Path(td)/NOTEBOOK
        write_notebook(src,directory=RUNTIME,manifest=MANIFEST)
        check(digest(src)==BOOK_SHA, "control notebook mismatch")
        return src.read_bytes()


def report_files():
    paths = set(FILES) | set(EXTRAS) | {VIEW, REPORT_DOC}
    for folder,pattern in (("scripts","pl_*results.py"), ("docs/measurements","*.csv"),
                           ("docs/measurements/hp26yz2","**/*.csv"),
                           ("docs/measurements/"+MEASUREMENTS,"*.csv"),
                           ("sw/dhry","*")):
        for p in (ROOT/folder).glob(pattern):
            if p.suffix in (".py",".csv",".c",".h",".S",".ld"):
                paths.add(p.relative_to(ROOT).as_posix())
    paths.add("docs/measurements/"+MEASUREMENTS+"/SHA256SUMS")
    out = {"README.md":INTRO.encode(), NOTEBOOK:notebook()}
    for name in sorted(paths):
        source = ROOT/name
        check(source.resolve().is_relative_to(ROOT) and not source.is_symlink(), name)
        out[name] = source.read_bytes()
    for name, blob in out.items():
        if name.endswith(".md"):
            for raw in re.findall(r"\]\(([^)]+)\)",blob.decode()):
                target = raw.split("#",1)[0]
                if target and "://" not in target:
                    key = (ROOT/name).parent.joinpath(target).resolve().relative_to(ROOT).as_posix()
                    check(key in out, "unresolved reference "+name+" -> "+key)
    return out


def inputs(release):
    kits = release/"native" if (release/"native").is_dir() else release/NATIVE
    values = {name:(kits if name.endswith(".tar.gz") else release)/name
              for name in ARCHIVES}
    for name,path in values.items():
        check(digest(path) == ARCHIVES[name], "bad archive "+name)
    return values


def verify_archive(path, root, expected=None):
    with ZipFile(path) as archive:
        items = archive.namelist()
        check(len(set(n.casefold() for n in items))==len(items), "duplicate ZIP paths")
        for entry in archive.infolist():
            name = entry.filename
            check(name.startswith(root+"/") and "\\" not in name and ":" not in name and
                  ".." not in PurePosixPath(name).parts and name==PurePosixPath(name).as_posix() and
                  (entry.external_attr>>16) & 0o170000 == 0o100000, "unexpected member "+name)
        listed = archive.read(root+"/SHA256SUMS").decode("utf-8").splitlines()
        checks = {}
        for row in listed:
            h,name = row.split("  ",1)
            check(re.fullmatch(r"[0-9a-f]{64}",h) and name not in checks, "bad digest manifest")
            checks[name]=h
        check(sorted(items)==sorted(root+"/"+key for key in [*checks,"SHA256SUMS"]), "file set")
        if expected is not None:
            check(expected==checks,"source and ZIP differ")
        for key,h in checks.items():
            worker=sha256()
            with archive.open(root+"/"+key) as fp:
                for block in iter(lambda: fp.read(1<<20),b""):
                    worker.update(block)
            check(worker.hexdigest()==h,"CRC or digest mismatch "+key)
        return checks


def write_archive(directory,name,files):
    directory.mkdir(exist_ok=True,parents=True)
    dest=directory/(name+".zip")
    sidecar=dest.with_suffix(".sha256")
    check(not dest.exists() and not sidecar.exists(),"choose a new output path")
    checks={k:(digest_bytes(v) if isinstance(v,bytes) else digest(v)) for k,v in sorted(files.items())}
    listing="".join(h+"  "+k+"\n" for k,h in checks.items()).encode()
    with TemporaryDirectory(dir=directory) as work:
        tmp=Path(work)/dest.name
        with ZipFile(tmp,"x") as archive:
            for key,src in sorted(files.items()):
                # Inputs are mostly precompressed. Store the small files too,
                # so packaging is repeatable across system zlib versions.
                add(archive,name+"/"+key,src,store=True)
            add(archive,name+"/SHA256SUMS",listing,store=True)
        verify_archive(tmp,name,checks)
        sha=digest(tmp)
        check(not dest.exists(),"destination changed")
        # Hard link promotion fails if another builder won the race.
        # Windows also supports atomic, no-replace renames on exFAT.
        if sys.platform == "win32":
            tmp.rename(dest)
        else:
            dest.hardlink_to(tmp)
        with sidecar.open("x",encoding="utf-8",newline="\n") as out:
            out.write(sha+"  "+dest.name+"\n")
    print(f"{dest.name} {len(files)+1} files {dest.stat().st_size} bytes SHA256 {sha}")
    return dest


def build(release, directory):
    from report_100 import generate
    with redirect_stdout(StringIO()):
        replay(BASE)
    files = report_files()
    check(generate(BASE).encode() == files[VIEW], "report differs from public tables")
    for name in ("board/shortcheck.py", "board/LinkStress.ps1", "board/LanBench.ps1",
                 "examples/pl-stress.sh", "examples/pl-matrix.sh", "examples/pl-auto.sh",
                 "examples/board-build/pl-series.sh", "examples/digit-search/knn.c",
                 "examples/digit-search/interactive.c", "sw/mcclock.c", "sw/mc_gemm.c",
                 "sw/mc_gemm.h", "sw/mcgemm.c", "sw/mc_platform.h", "sw/init"):
        check(name in files, name)
    artifacts = inputs(release)
    check(all(not (directory/(stem+suffix)).exists() for stem in (REPORT,BUNDLE)
              for suffix in (".zip",".sha256")), "choose a new output path")
    with ZipFile(artifacts[RUNTIME+".zip"]) as os:
        check(digest_bytes(os.read(RUNTIME+"/SHA256SUMS")) == MANIFEST, "wrong runtime manifest")
        meta = json.loads(os.read(RUNTIME+"/implementation.json"))
        check(meta["version"] == VERSION, "wrong runtime version")
        sources = json.loads(os.read(RUNTIME+"/source-inputs.json"))
        for key, blob in files.items():
            if key.startswith(("board/","examples/","sw/","rtl/")) and key in sources and not key.endswith(".md"):
                check(digest_bytes(blob) == sources[key], "changed test or source "+key)
        check(os.read(RUNTIME+"/examples/board-build/install-kit.sh") ==
              files["examples/board-build/install-kit.sh"], "installer changed")
    report = write_archive(directory,REPORT,files)
    bundle = {("native/" if n.endswith(".tar.gz") else "")+n:path for n,path in artifacts.items()}
    for name in ARCHIVES:
        if name.endswith(".tar.gz"):
            bundle["native/"+name+".sha256"] = (ARCHIVES[name]+"  "+name+"\n").encode("ascii")
    bundle[RUNTIME+".sha256"]="".join(f"{v}  {k}\n" for k,v in ARCHIVES.items() if k.endswith(".zip")).encode()
    bundle[report.name]=report
    bundle[report.with_suffix(".sha256").name]=report.with_suffix(".sha256")
    bundle.update({"README.md":files["docs/QUICKSTART-1.0.md"],
                   "验收记录.md":standalone_report(files[REPORT_DOC]),
                   "MoreCore-OS-1.0.html":files[VIEW],NOTEBOOK:files[NOTEBOOK],
                   "Verify.ps1":files["scripts/Verify.ps1"],
                   "native/install-kit.sh":files["examples/board-build/install-kit.sh"],
                   "native/activate.sh":files["examples/board-build/activate.sh"],
                   "LICENSE":files["LICENSE"],"NOTICE":files["NOTICE"]})
    return write_archive(directory,BUNDLE,bundle)


def standalone_report(blob):
    # This copy sits outside the evidence folder. Avoid dead relative links.
    body=blob.decode().replace("(hp26yz2-1.0.html)", "(MoreCore-OS-1.0.html)")
    body=body.replace("(QUICKSTART-1.0.md)", "(README.md)")
    body=re.sub(r"\[([^\]]+)\]\((?!(?:MoreCore-OS-1\.0\.html|README\.md)\))[^)]+\)",r"\1",body)
    body=body.replace(" · 验收标准 · 板端指南 · 移植与构建",
                      "\n\n详细指南、逐轮数据和脚本在同目录的 `"+REPORT+".zip` 中。"
                      "解压后打开其中的 `docs/QUALIFICATION-1.0.md` 可沿链接逐项查看。")
    return body.encode()


if __name__=="__main__":
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("directory",type=Path)
    cli.add_argument("--release",type=Path,default=ROOT/"release")
    args=cli.parse_args()
    build(args.release,args.directory)
