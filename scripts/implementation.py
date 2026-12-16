#!/usr/bin/env python3
"""Read *routed*, full-chip Vivado reports. Never infer frequency from slack."""
from pathlib import Path
import json
import re
import sys
from clock_report import generators


def implementation(folder):
    def read(name):
        return (Path(folder)/(name+".rpt")).read_text(errors="replace")

    t = read("timing")
    if not re.search(r"Design State\s+: (?:Routed|Physopt postRoute)\s*$", t, re.M):
        raise ValueError("routed timing report required")
    summary = re.search(r"WNS\(ns\).*?\n\s*-[-\s]+\n([ .0-9-]+)", t)
    values = [float(x) for x in summary[1].split()]
    if len(values) != 12:
        raise ValueError("unrecognized timing summary")
    u = read("utilization")

    def used(name):
        return float(re.search(r"\| "+name+r"\s*\|\s*([0-9.]+)",u)[1])

    h = read("hierarchy")
    n = len(re.findall(r"\.populated\.hart\s*\|\s*mc_core", h))
    clocks = read("clocks")
    period, pll = generators(folder, clocks)
    cons = dict((a,int(b)) for a,b in re.findall(r"checking (\w+) \((\d+)\)",read("constraints")))
    routable, routed, errors = (int(re.search(r"# of "+field+r"\.+\s*:\s*(\d+)",read("route"))[1])
                                for field in ("routable nets","fully routed nets","nets with routing errors"))
    skew = read("skew")
    cdc = read("cdc")
    drc = read("drc")
    tests = {
        "device": bool(re.search(r"Device\s+: 7z020-clg484",t)) and "Speed File   : -2" in t,
        "complete": routable == routed and errors == 0 and n > 0 and "Design       : mc_top" in t,
        "setup_hold_width": min(values[0],values[4],values[8]) >= 0 and values[2]==values[6]==values[10]==0,
        "clock": 0 < period < 6.25,
        "constraints": all(cons.get(key)==0 for key in ("no_clock","constant_clock","loops","latch_loops",
            "unconstrained_internal_endpoints","multiple_clock","generated_clocks")),
        "bus_skew": "Slack (VIOLATED)" not in skew and "Slack (MET)" in skew,
        "drc": not re.search(r"\|\s*(?:Error|Critical Warning)\s*\|",drc,re.I),
        "cdc": not re.search(r"CDC-\d+\s+Critical",cdc,re.I)
    }
    return dict(harts=n, period_ns=period, MHz=round(pll.get("pll_hz",1e9/period)/1e6,4),
                WNS=values[0], WHS=values[4], WPWS=values[8],
                LUT=int(used("Slice LUTs")), FF=int(used("Slice Registers")),
                BRAM=used("Block RAM Tile"), DSP=int(used("DSPs")),
                route_errors=errors, missing_output_delay=cons.get("no_output_delay"),
                skew_pass=skew.count("Slack (MET)"),
                cdc_warnings=len(re.findall(r"^\s*\d+\s+CDC-\d+\s+Warning",cdc,re.M)),
                checks=tests, passed=all(tests.values()),**pll)


if __name__ == "__main__":
    good = True
    for name in sys.argv[1:]:
        try:
            report = implementation(name)
            print(name, json.dumps(report,ensure_ascii=False))
            good &= report["passed"]
        except (ValueError, TypeError, OSError, IndexError) as e:
            print(name, "incomplete or unsupported reports:", e, file=sys.stderr)
            good = False
    sys.exit(0 if good else 1)
