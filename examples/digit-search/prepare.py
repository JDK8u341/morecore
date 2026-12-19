#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Prepare the published Optdigits split and independent 1-nearest-neighbor answers."""
import argparse
import hashlib
from pathlib import Path
import struct
import urllib.request

URL = "https://www.openml.org/data/v1/download/28/optdigits.arff"
SHA256 = "e86f102c957f41c7022b187766b0f9949a54ae8cedc492de1cc29765f060358a"


def read_rows(raw):
    if hashlib.sha256(raw).hexdigest() != SHA256:
        raise ValueError("unexpected Optdigits input checksum")
    rows = [bytes(int(c) for c in r.split(b",")) for r in raw.split(b"@data\n", 1)[1].splitlines()
            if r.strip() and not r.startswith(b"%")]
    if len(rows) != 5620 or any(len(r) != 65 or max(r[:-1]) > 16 or r[-1] > 9 for r in rows):
        raise ValueError("unexpected digit data")
    return rows[:3823], rows[3823:]


def nearest(gallery, query):
    # Plain squared differences with no pruning, packing, or norm transform.
    # Python's tuple ordering chooses the lower row ID for ties.
    return min((sum((x - y) ** 2 for x, y in zip(q, query)), i)
               for i, q in enumerate(gallery))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, help="already downloaded optdigits.arff")
    parser.add_argument("--out", default=Path("."), type=Path)
    args = parser.parse_args()
    raw = args.source.read_bytes() if args.source else urllib.request.urlopen(URL, timeout=60).read()
    train, test = read_rows(raw)
    gallery = [r[:-1] for r in train]
    correct = 0
    answer = bytearray()
    for row in test:
        dist, index = nearest(gallery, row[:-1])
        correct += train[index][-1] == row[-1]
        answer.extend(struct.pack("<HH", index, dist))
    args.out.mkdir(exist_ok=True, parents=True)
    for name, data in [("digits.dat", b"".join(train + test)), ("expected.dat", answer)]:
        print(hashlib.sha256(data).hexdigest(), name)
        (args.out / name).write_bytes(data)
    print(f"1-NN {correct}/{len(test)} = {correct / len(test):.3%}")


if __name__ == "__main__":
    main()
