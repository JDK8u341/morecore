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


def linux_samples(text):
    """Recompute each Linux FMA interval from all pinned workers."""
    rows=[]
    for line in text.splitlines():
        stamp=re.fullmatch(r"FMA hart=(\d+) begin=(\d+) end=(\d+)",line.strip())
        if stamp:
            rows.append(tuple(map(int,stamp.groups())))
            continue
        if not line.startswith("FMA PASS"):
            continue
        total=re.fullmatch(r"FMA PASS (\d+) CPUs loops=(\d+) instructions=(\d+) elapsed_ns=(\d+) "
                           r"overlap_ns=(\d+) MFLOPS=(\d+)\.(\d{3})",line.strip())
        check(total,"bad Linux FMA summary")
        n,loops,ops,elapsed,overlap,whole,part=map(int,total.groups())
        length,common,shortest=window(rows,n)
        check((elapsed,overlap)==(length,common),"Linux FMA timer mismatch")
        check(1<=loops<=65536 and ops==n*loops*128,"Linux FMA count mismatch")
        check(whole*1000+part==ops*2000000//elapsed,"Linux MFLOPS mismatch")
        yield dict(harts=n,loops=loops,instructions=ops,elapsed_ns=elapsed,shortest_ns=shortest,
                   overlap_ns=common,mixed_mflops=ops*2000/elapsed)
        rows=[]
    check(not rows,"incomplete Linux FMA measurement")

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
    p.add_argument("--linux",action="store_true",help="audit fpbench raw Linux timestamps")
    a=p.parse_args()
    for log in a.log:
        if a.linux:
            samples=list(linux_samples(log.read_text()))
            check(samples and all(a.cores in (None,r["harts"]) for r in samples),"unexpected Linux FMA sample")
            for r in samples:
                print(log.name,r)
        else:
            print(log.name,measure(log.read_text(),a.cores))
