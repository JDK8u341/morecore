#!/usr/bin/env python3
"""Summarize routed/placed paths by launch and capture register group."""
from collections import defaultdict
from pathlib import Path
import re, sys

def simplify(pin):
    pin = re.sub(r'.*cluster\[\d+\].lane\[\d+\].populated.hart/', 'core/', pin)
    pin = re.sub(r'^bridge/soc/', '', pin)
    pin = re.sub(r'\[\d+\]', '', pin)
    return re.sub(r'_reg(_replica(_\d+)?)?/', '/', pin)

def summarize(file):
    paths = defaultdict(list)
    for row in Path(file).read_text().splitlines():
        slack, src, dst = row.split()
        if float(slack) < 0:
            paths[simplify(src),simplify(dst)].append(float(slack))
    print(file, sum(map(len,paths.values())), "violations")
    for (src,dst),v in sorted(paths.items(),key=lambda z:min(z[1]))[:40]:
        print(f"{min(v):7.3f} {sum(v):9.1f} {len(v):5d} {src} -> {dst}")
if __name__=="__main__":
    for f in sys.argv[1:]:
        summarize(f)
