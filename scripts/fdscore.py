#!/usr/bin/env python3
"""Check the mixed-FMA instruction count and concurrent wall time."""
import argparse
from pathlib import Path
import re
from score import HART, check, window

def parse(text, n=None, loops=4096):
    marker="RV32FD mixed FMADD.S and FMADD.D"
    check(text.count(marker)==1,"expected one F/D throughput test")
    part=text.split(marker)[1].split("ID=")[0]
    match=re.findall(r"FDRATE PASS fmadd=0x([0-9a-f]+) cycles=0x([0-9a-f]+) overlap=0x([0-9a-f]+)",part)
    check(len(match)==1 and "FAIL" not in part,"F/D throughput validation failed")
    jobs=[tuple(int(v,16) for v in row) for row in HART.findall(part)]
    if n is None:
        n=len(jobs)
    elapsed,overlap,shortest=window(jobs,n)
    ops,ticks,common=(int(v,16) for v in match[0])
    check((elapsed,overlap)==(ticks,common),"inconsistent F/D throughput window")
    check(ops==n*loops*128,"unexpected FMADD count")
    check(shortest>=loops*128 and ticks>=ops,"impossible issue rate")
    return dict(harts=n,instructions=ops,cycles=ticks,overlap=common,cycles_per_fma=ticks/ops)

def measure(text, n=None):
    result=parse(text,n)
    freq=re.search(r"clock=([0-9.]+) MHz",text)
    check(freq and float(freq[1])>160,"missing physical clock")
    result["mixed_mflops"]=2*float(freq[1])/result["cycles_per_fma"]
    return result

if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("log",type=Path,nargs="+")
    p.add_argument("--cores",type=int)
    a=p.parse_args()
    for log in a.log:
        print(log.name,measure(log.read_text(),a.cores))
