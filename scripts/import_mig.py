#!/usr/bin/env python3
"""Check and import a locally supplied AC880 PL DDR3 MIG project."""
from pathlib import Path
import argparse
import hashlib

root=Path(__file__).resolve().parents[1]
target=root/"board/mig_b.prj"
expected="fd68c9cfad798380382b7089175c596811cb9d30e2dbb0f10b13fea8d8977703"

def match(path):
    return path.is_file() and hashlib.sha256(path.read_bytes()).hexdigest()==expected

p=argparse.ArgumentParser(description=__doc__)
p.add_argument("source",nargs="?",type=Path,help="vendor mig_b.prj or its DDR test directory")
args=p.parse_args()
if target.exists():
    if not match(target):
        p.error("Existing board/mig_b.prj differs from the validated AC880 profile. No files changed.")
    print("AC880 MIG verified",expected)
else:
    if not args.source:
        p.error("Supply the AC880 ch32_ac880_ddr_test directory or its mig_b.prj")
    files=args.source.rglob("mig_b.prj") if args.source.is_dir() else [args.source]
    src=next((path for path in files if match(path)),None)
    if not src:
        p.error("No matching AC880 DDR3 profile found. Expected SHA-256 "+expected)
    with target.open("xb") as f:
        f.write(src.read_bytes())
    if not match(target):
        p.error("Copied profile failed integrity check")
    print("AC880 MIG imported",expected)
