#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Make the AC880 Pro 1.1 kit from verified runtime, sources and board results."""
import argparse
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile

from pack_100 import verify_archive, write_archive
from platform_archive import digest_bytes
from platform_notebook import write_notebook
from release_100 import ARCHIVES, BIT, NATIVE, digest
from replay_110 import RESULTS, RUNTIME, chart, render
from score import check
from verify_100 import verify_tar


BUNDLE = "MoreCore-OS-1.1.0-AC880-Pro"
NOTEBOOK = "MoreCore-OS-1.1.ipynb"


def payload(release):
    """Verify both nested manifests and their exact pairing before packaging."""
    parts = (RUNTIME, "src-" + RUNTIME)
    files = {name+".zip": release/(name+".zip") for name in parts}
    listing = "".join(digest(path)+"  "+name+"\n" for name, path in files.items()).encode()
    check((release/(RUNTIME+".sha256")).read_bytes() == listing, "wrong release checksums")
    files[RUNTIME+".sha256"] = listing
    for name in parts:
        verify_archive(files[name+".zip"], name)
    with ZipFile(files[RUNTIME+".zip"]) as run, ZipFile(files["src-"+RUNTIME+".zip"]) as src:
        def runtime(key):
            return run.read(RUNTIME+"/"+key)

        def source(key):
            return src.read("src-"+RUNTIME+"/"+key)

        for name in ("SHA256SUMS", "implementation.json", "source-inputs.json",
                     "os-build.json", "MoreCore-OS.ipynb"):
            check(runtime(name) == source("evidence/"+name), "unpaired "+name)
        inputs = json.loads(runtime("source-inputs.json"))
        for name, expected in inputs.items():
            check(digest_bytes(source(name)) == expected, "changed source "+name)
        meta = json.loads(runtime("implementation.json"))
        check(meta["passed"] and meta["version"] == "1.1.0" and meta["run"] == "hp26yz2"
              and meta["board"] == "ac880-pro" and meta["directory"] == RUNTIME
              and meta["rootfs"] == "overlay" and meta["storage_image"] == "pl-system.ext4"
              and meta["bitstream_sha256"] == digest_bytes(runtime("morecore.bit")) == BIT,
              "wrong runtime or bitstream")
        manifest = digest_bytes(runtime("SHA256SUMS"))
        with TemporaryDirectory() as td:
            book = Path(td)/NOTEBOOK
            write_notebook(book, directory=RUNTIME, manifest=manifest)
            files[NOTEBOOK] = book.read_bytes()
            write_notebook(book, directory=RUNTIME)
            check(book.read_bytes() == runtime("MoreCore-OS.ipynb"), "wrong notebook generator")
        for path, key in (("README.md", "docs/QUICKSTART-1.1.md"),
                          ("Verify.ps1", "scripts/Verify.ps1"),
                          ("native/install-kit.sh", "examples/board-build/install-kit.sh"),
                          ("native/activate.sh", "examples/board-build/activate.sh"),
                          ("LICENSE", "LICENSE"), ("NOTICE", "NOTICE")):
            files[path] = source(key)
    return files, manifest


def build(release, directory, results):
    files, manifest = payload(release)
    data = json.loads(results.read_bytes())
    check(data["manifest_sha256"] == manifest, "measurements belong to another payload")
    files["验收记录.md"] = render(data).encode("utf-8")
    files["hp26yz2-1.1.html"] = chart(data).encode("utf-8")
    # Publish only an explicitly validated set of aggregate results. Never
    # package the private directories containing SSH or storage migration logs.
    files["measurements.json"] = (json.dumps(data, indent=2, sort_keys=True)+"\n").encode()
    kits = release/"native" if (release/"native").is_dir() else release/NATIVE
    for name, expected in ARCHIVES.items():
        if not name.endswith(".tar.gz"):
            continue
        path = kits/name
        check(digest(path) == expected, "unrecognized native archive "+name)
        verify_tar(path, not name.startswith("src-"))
        files["native/"+name] = path
        files["native/"+name+".sha256"] = (expected+"  "+name+"\n").encode()
    check(len(files) == 21, "unexpected kit size")
    return write_archive(directory, BUNDLE, files)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("release", type=Path)
    cli.add_argument("--results", type=Path, default=RESULTS)
    cli.add_argument("--out", type=Path)
    args = cli.parse_args()
    build(args.release, args.out or args.release, args.results)
