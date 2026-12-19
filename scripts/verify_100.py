#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Verify immutable 1.0.0 files and tests without using PYNQ."""
from pathlib import Path
from zipfile import ZipFile, Path as ZipPath
from hashlib import sha256
import tarfile
import argparse

from release_100 import ARCHIVES, MANIFEST, NATIVE, RUNTIME, digest
from capture_100 import boot_images, verify_runtime
from score import check


def verify_tar(path, tools):
    with tarfile.open(path) as archive:
        root = path.name.removesuffix(".tar.gz")
        data = {}
        links = {}
        listing = None
        for member in archive:
            parts = Path(member.name).parts
            check(parts and parts[0] == root and ".." not in parts, "unexpected kit path")
            if member.isdir():
                continue
            n = member.name[len(root)+1:]
            check(n not in data and n not in links, "duplicate kit member")
            if member.issym():
                links[n] = member.linkname
                continue
            check(member.isfile(), "unexpected special file")
            source = archive.extractfile(member)
            if n=="SHA256SUMS":
                check(listing is None, "duplicate kit manifest")
                payload=source.read()
                listing=payload.decode().splitlines()
                stamp=sha256(payload).hexdigest()
                continue
            worker = sha256()
            for chunk in iter(lambda:source.read(1<<20),b""):
                worker.update(chunk)
            data[n] = worker.hexdigest()
        check(listing, "missing kit manifest")
        expected={row.split("  ",1)[1].removeprefix("./"):row[:64] for row in listing}
        check(data==expected and len(data)==len(listing), "kit data and manifest differ")
        if tools:
            desired={"bin/cc":"gcc","bin/c++":"g++","usr/lib":"../lib","usr/include":"../include"}
            desired.update({"cache-bin/"+x:"../bin/ccache" for x in ("cc","gcc","c++","g++")})
            check(links==desired,"unexpected kit links")
            check("bin/gcc" in data and "bin/g++" in data and "bin/mc-make" in data, "missing compiler")
        print(f"PASS {path.name} {len(data)} files, {len(links)} symlinks, manifest {stamp}")


def verify(release):
    # Check receipt hashes before reading nested archives.
    for name,expected in ARCHIVES.items():
        native=name.endswith(".tar.gz")
        kitdir = release/"native" if (release/"native").is_dir() else release/NATIVE
        src=(kitdir if native else release)/name
        check(digest(src)==expected,"unexpected archive digest "+name)
        if native:
            verify_tar(src,not name.startswith("src-"))
        else:
            top=name[:-4]
            with ZipFile(src) as z:
                # zipfile.Path can synthesize directory names on some Python
                # versions. Count only entries physically stored in this ZIP.
                entries=[item.filename for item in z.infolist()]
                check(len(set(entries))==len(entries), "duplicate OS member")
                sums=z.read(top+"/SHA256SUMS").decode().splitlines()
                check(len(sums)+1==len(entries),"unlisted OS file")
                for row in sums:
                    h,n=row.split("  ",1)
                    check(sha256(z.read(top+"/"+n)).hexdigest()==h,n)
                check(sha256(z.read(top+("/evidence/" if name.startswith("src-") else "/")+
                                    "SHA256SUMS")).hexdigest()==MANIFEST,"unknown release")
                if top == RUNTIME:
                    boot_images(ZipPath(z)/top)
                    print("PASS three ramdisks, CPU, PS boot clock and root df settings")
                print("PASS",name,len(entries),"members")
    if (release/RUNTIME).is_dir():
        verify_runtime(release/RUNTIME)


if __name__=="__main__":
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("release",type=Path)
    verify(cli.parse_args().release)
