#!/usr/bin/env python3
"""Export a tested configuration with the exact RTL captured by build.tcl.

The checked-in working directory can be for a later experiment. Pull the
hardware inputs from the synthesis snapshot and ARM tools from the payload.
"""
from pathlib import Path
import argparse
import hashlib
import json
import re
import shutil
import subprocess
import tempfile
import zipfile
from implementation import implementation

root=Path(__file__).resolve().parents[1]
release=root/"release"

def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

def files(src):
    for f in sorted(src.rglob("*")):
        if f.is_file() and "__pycache__" not in f.parts and f.suffix!=".pyc":
            yield f

def copy(src,dst):
    dst.parent.mkdir(parents=True,exist_ok=True)
    shutil.copy2(src,dst)

def copytree(src,dst):
    for f in files(src):
        copy(f,dst/f.relative_to(src))

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("name")
    p.add_argument("--hardware",help="build directory of synthesis inputs if the design was resumed")
    p.add_argument("--software",type=Path,default=root,help="snapshot containing sw and sim")
    p.add_argument("--extra",action="append",default=[],help="additional named report under reports/")
    args=p.parse_args()
    name=args.name
    assert re.fullmatch(r"[a-zA-Z0-9_-]+",name)
    pkg=release/name
    subprocess.run(["sha256sum","--quiet","-c","SHA256SUMS"],check=True,cwd=pkg)
    data=json.loads((pkg/"implementation.json").read_text())
    run=data["run"]
    hw=root/"build"/(args.hardware or run)/"source"
    rpt=root/"reports"/run
    assert hw.is_dir() and (hw/"rtl/core.sv").is_file()
    check=implementation(rpt)
    assert check["passed"] and all(data[k]==v for k,v in check.items())
    assert data["bitstream_sha256"]==digest(pkg/"morecore.bit")==digest(root/"images"/(run+".bit"))
    n=data["harts"]
    with tempfile.TemporaryDirectory(dir=release) as tmp:
        src=Path(tmp)/("src-"+name)
        for folder in ["rtl","board"]:
            for f in files(hw/folder):
                if f.suffix in (".tcl",".sv",".svh",".prj",".xdc",".v",".vh"):
                    copy(f,src/f.relative_to(hw))
        for f in pkg.iterdir():
            if f.is_file() and f.suffix in (".py",".c",".sh"):
                if f.name in ("score.py", "retest.py"):
                    assert digest(f) == digest(root/"scripts"/f.name)
                else:
                    copy(f,src/"board"/f.name)
        copy(root/"board/morecore.py",src/"board/morecore.py")
        for folder in ["sw","sim"]:
            copytree(args.software/folder,src/folder)
        for folder in ["scripts","docs"]:
            copytree(root/folder,src/folder)
        copytree(release/"MoreCore",src/"notebook")
        copytree(rpt,src/"reports"/run)
        copy(pkg/"implementation.json",src/"evidence/implementation.json")
        copy(pkg/"SHA256SUMS",src/"evidence/payload.sha256")
        for file in (root/"reports/board").glob(name+"-*"):
            if file.is_file() and file.suffix in [".log",".csv"]:
                copy(file,src/"reports/board"/file.name)
        for fn in args.extra:
            f=root/"reports"/fn
            assert f.resolve().is_relative_to((root/"reports").resolve()) and f.is_file()
            copy(f,src/"reports"/fn)
        for fn in ["shifts-%d.bin"%n,"mulrate-%d-2048000.bin"%n]:
            if (root/"images"/fn).is_file() and not (pkg/"images"/fn).is_file():
                copy(root/"images"/fn,src/"supplement"/fn)
        for fn in ("README.md",".gitignore","LICENSE","NOTICE"):
            if (root/fn).is_file():
                copy(root/fn,src/fn)
        copytree(root/"LICENSES",src/"LICENSES")
        (src/"BUILD.txt").write_text(
            f"Package {name}\nVivado run {run}\nHardware snapshot {hw.parent.name}\n"
            f"N={n}\nCORE_HZ={data['timebase']}\nDEFAULT_HZ={data['default_tick']}\n"
            f"Bitstream SHA256 {data['bitstream_sha256']}\n"
            "Files under rtl and hardware sources in board are the synthesis inputs.\n"
            "Use an empty work directory for rebuilding. Keep reports intact.\n"
            f"N={n} CORE_HZ={data['timebase']} JOBS=2 bash scripts/rebuild.sh\n"
            "vivado -mode batch -source board/ip.tcl\n"
            f"vivado -mode batch -source board/build.tcl -tclargs {n} rebuilt\n"
            f"python3 scripts/package.py rebuilt --name retest --tick {data['default_tick']} --hz {data['timebase']}\n")
        manifest="".join(f"{digest(f)}  {f.relative_to(src).as_posix()}\n" for f in files(src))
        (src/"SHA256SUMS").write_text(manifest)
        zfile=Path(tmp)/(src.name+".zip")
        with zipfile.ZipFile(zfile,"w",zipfile.ZIP_DEFLATED,compresslevel=6) as z:
            for f in files(src):
                z.write(f,f.relative_to(tmp))
        with zipfile.ZipFile(zfile) as z:
            if z.testzip() is not None:
                raise ValueError("ZIP verification failed")
        dest=release/zfile.name
        zfile.replace(dest)
        print(dest,digest(dest))

if __name__=="__main__":
    main()
