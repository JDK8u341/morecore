#!/usr/bin/env python3
"""Measure independent RV32 MUL throughput by all-hart wall time."""
import argparse
from pathlib import Path
import re

from score import window, HART, check

def measure(text):
    freq=re.search(r"clock=([0-9.]+) MHz",text)
    check(freq and float(freq[1])>160,"missing physical clock")
    hz=float(freq[1])*1e6
    part=text.split("RV32M MUL independent throughput")[-1].split("ID=")[0]
    r=re.search(r"MULRATE PASS products=0x([0-9a-f]+) cycles=0x([0-9a-f]+) overlap=0x([0-9a-f]+)",part)
    check(r and "MULRATE FAIL" not in part,"MUL validation failed")
    jobs=[tuple(int(v,16) for v in row) for row in HART.findall(part)]
    n=len(jobs)
    total,ticks,common=(int(v,16) for v in r.groups())
    elapsed,overlap,shortest=window(jobs,n)
    check((ticks,common)==(elapsed,overlap),"inconsistent timing")
    check(total==n*2048000*256,"unexpected instruction count")
    check(shortest* n>=total,"impossible rate for single issue")
    return (f"{n} cores, {total} verified MUL instructions, {elapsed} cycles, "
            f"wall={elapsed/hz:.6f} s, simultaneous={overlap/hz:.6f} s, "
            f"{total/ticks/n:.6f} MUL per hart-cycle, {total/ticks*hz/1e9:.6f} GMUL/s")

if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("log",type=Path,nargs="+")
    for log in p.parse_args().log:
        print(log.name,measure(log.read_text()))
