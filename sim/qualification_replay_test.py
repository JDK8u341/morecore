#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Verify that damaged or mixed public timing tables fail offline replay."""
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from shutil import copyfile, copytree
import csv
import sys
from tempfile import TemporaryDirectory

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root/"scripts"))
from qualification_replay import replay


def main():
    source = root/"docs/measurements"
    with TemporaryDirectory() as work:
        temp = Path(work)
        copytree(source/"hp26yz2", temp/"hp26yz2")
        for file in ("hp26yz2-native.csv", "hp26yz2-short.csv"):
            copyfile(source/file, temp/file)

        def verify():
            with redirect_stdout(StringIO()):
                replay(temp)

        verify()
        tests = 0

        def reject(file, key=None, value=None, index=0):
            nonlocal tests
            path = temp/file
            with path.open(newline="", encoding="ascii") as stream:
                header, *rows = csv.reader(stream)
            if key is None:
                rows.pop(index)
            elif key == "swap":
                rows[index], rows[index+1] = rows[index+1], rows[index]
            else:
                position = header.index(key)
                if rows[index][position] == value:
                    raise AssertionError("case did not change data")
                rows[index][position] = value
            with path.open("w", newline="", encoding="ascii") as stream:
                csv.writer(stream).writerows([header, *rows])
            try:
                verify()
            except ValueError:
                tests += 1
            else:
                raise AssertionError(f"accepted damage to {file} {key}")
            finally:
                copyfile(source/file, path)

        reject("hp26yz2-short.csv", "elapsed_us", "0")
        reject("hp26yz2-short.csv", "manifest_sha256", "0"*64)
        reject("hp26yz2-short.csv", index=-1)
        reject("hp26yz2-native.csv", "cc1_sha256", "0"*64)
        reject("hp26yz2-native.csv", "swap")
        reject("hp26yz2-native.csv", "edit_us", "-1")
        reject("hp26yz2-native.csv", "jobs", "8")
        reject("hp26yz2-native.csv", index=-1)
        for prefix in ("hp26yz2/", "hp26yz2/dhrystone/image/", "hp26yz2/dhrystone/musl/"):
            reject(prefix + "os-trials.csv", "arm_wall_s", "inf")
            reject(prefix + "os-trials.csv", "DMIPS", "9999")
            reject(prefix + "os-trials.csv", "elapsed", "1")
            reject(prefix + "os-workers.csv", "cpu", "1")
            reject(prefix + "os-workers.csv", index=-1)
        reject("hp26yz2/dhrystone/programs.csv", "swap")
        reject("hp26yz2/dhrystone/programs.csv", index=-1)
        for file in ("gemm.csv", "gemm-auto-build.csv", "gemm-auto.csv"):
            path = "hp26yz2/"+file
            reject(path, "executable_sha256", "b"*64)
            reject(path, "checked", "1")
            reject(path, "close_us", "0")
            reject(path, "call2_us", "4")
            reject(path, "workers", "0")
            reject(path, "swap")
            reject(path, index=-1)
        verify()
        print(f"PASS {tests} damaged tables rejected, originals unchanged")


if __name__ == "__main__":
    main()
