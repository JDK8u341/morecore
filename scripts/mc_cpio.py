#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Read the newc initramfs without unpacking files onto the host."""
import gzip


def binaries(archive):
    data = gzip.decompress(archive.read_bytes())
    p = 0
    while True:
        if data[p:p+6] != b"070701" or p+110 > len(data):
            raise ValueError("invalid newc header")
        length = int(data[p+54:p+62], 16)
        size = int(data[p+94:p+102], 16)
        end = p+110+size
        start = (end+3) & ~3
        if size < 1 or length < 0 or start+length > len(data) or data[end-1] != 0:
            raise ValueError("invalid newc entry")
        name = data[p+110:end-1].decode()
        if name == "TRAILER!!!":
            return
        yield name.lstrip("/"), data[start:start+length]
        p = (start+length+3) & ~3
