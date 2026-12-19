#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Corrupt local copies of the release evidence, rechecking both hashes and data."""
import argparse
from contextlib import redirect_stdout
import csv
from io import StringIO
from pathlib import Path
from shutil import copyfile, copytree
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0,str(Path(__file__).resolve().parents[1]/"scripts"))
from release_100 import digest
from replay_100 import BASE, TABLES, replay


def exercise(original):
    tests = 0
    with TemporaryDirectory() as tmp:
        d = Path(tmp)/"measurements"
        copytree(original, d)

        def run():
            with redirect_stdout(StringIO()):
                replay(d)

        def expect(msg):
            nonlocal tests
            try:
                run()
            except ValueError as exc:
                if msg and msg not in str(exc):
                    raise AssertionError(f"expected {msg}, got {exc}") from exc
                tests += 1
            else:
                raise AssertionError(f"accepted damaged data ({msg})")

        def change(name, field, value, *, all_rows=False, message=""):
            path = d/(name+".csv")
            with path.open("r",newline="",encoding="ascii") as src:
                header,*rows = csv.reader(src)
            if field=="swap":
                rows[0],rows[1] = rows[1],rows[0]
            elif field=="drop":
                rows.pop()
            else:
                col = header.index(field)
                for row in rows if all_rows else rows[:1]:
                    if row[col] == value:
                        raise AssertionError(f"no mutation {name}/{field}")
                    row[col]=value
            with path.open("w",newline="",encoding="ascii") as dest:
                csv.writer(dest,lineterminator="\n").writerows([header,*rows])
            expect("changed table")
            # Ensure format and content checks still catch the defect even
            # when a damaged export has been paired with regenerated hashes.
            with (d/"SHA256SUMS").open("w",encoding="ascii",newline="\n") as out:
                for item in sorted(d.glob("*.csv")):
                    out.write(digest(item)+"  "+item.name+"\n")
            expect(message)
            copyfile(original/path.name,path)
            copyfile(original/"SHA256SUMS", d/"SHA256SUMS")

        run()
        for name in TABLES:
            path=d/(name+".csv")
            path.unlink()
            expect("missing or unexpected")
            copyfile(original/path.name, path)
            change(name,"drop",None)
            change(name,"swap",None)
        change("os-trials","DMIPS","1234")
        change("os-trials","arm_wall_s","nan")
        change("os-trials","bitstream_sha256","0"*64,all_rows=True)
        change("os-workers","end","0")
        change("native","cc1_sha256","0"*64,all_rows=True,message="wrong developer kit")
        change("native","jobs","8",all_rows=True)
        change("native","full_us","1800000001",all_rows=True,message="threshold")
        change("native","edit_us","60000001",all_rows=True,message="threshold")
        change("gemm","checked","1")
        change("gemm","call2_us","20")
        change("gemm-auto","executable_sha256","c"*64,all_rows=True)
        change("gemm-auto","setup_us","0")
        change("clients","result","4294967295")
        change("clients","end_us","0")
        change("clients","cpu","0")
        change("search","checked","1")
        change("search","correct","1797")
        change("search","process_us","1")
        change("boot-clock","source","RTC")
        change("boot-clock","span_ms","5010")
        change("boot-clock","manifest_sha256","1"*64)
        change("offset","span_ns","0")
        change("offset","pl_minus_ps_ns","5000000000")
        change("links","mib_each_way","12")
        change("links","to_pl_mib_s","NaN")
        change("memory","pl_kib","4096")
        change("memory","ps_high_kib","0")
        change("memory","fill_ms","1")
        change("memory","ps_check_mib_s","1000.00")
        change("memory","pool_alloc_ms","600000")
        change("memory","free_pool_kib","65536")
        change("memory","elapsed_us","50000")
        change("short","elapsed_us","0")
        change("short","manifest_sha256","f"*64,all_rows=True)
        run()
        with redirect_stdout(StringIO()):
            replay(original)
        print(f"PASS {tests} damaged, reordered or incomplete release tables rejected")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--folder",type=Path,default=BASE)
    exercise(cli.parse_args().folder)
