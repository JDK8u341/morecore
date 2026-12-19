#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Generate the offline 1.0.0 report from the validated public timing tables."""
import argparse
from base64 import b64encode
from collections import defaultdict
from contextlib import redirect_stdout
import csv
from html import escape
from io import StringIO
import json
from pathlib import Path
from statistics import median

from pl_clients_results import replay as clients
from pl_stress_results import replay_times
from replay_100 import BASE, replay
from release_100 import BIT, MANIFEST, VERSION

ROOT = Path(__file__).resolve().parents[1]


def rows(path):
    with path.open(newline="", encoding="ascii") as stream:
        return list(csv.DictReader(stream))


def matrix_values(folder):
    data = defaultdict(list)
    for kind in ("gemm","gemm-auto"):
        for row in rows(folder/(kind+".csv")):
            calls = int(row["calls"])
            mode = row.get("mode", row["workers"])
            label = "auto" if mode=="auto" else "fixed" if kind=="gemm-auto" else mode
            us = [int(row[f"call{i}_us"]) for i in range(1,calls+1)]
            elapsed = (int(row["setup_us"])+sum(us)+int(row["close_us"]))/calls
            data[(calls,int(row["n"]),label,int(row["workers"]))].append(elapsed)
    pairs = []
    for calls in (1,4):
        for n in (64,104,160,208,256,320,384,416,512):
            for ref, alt in (("13","26"), ("auto","fixed")):
                pair = []
                for key in (ref,alt):
                    for (k,dim,name,h), sample in data.items():
                        if (k,dim,name)==(calls,n,key):
                            pair.append([h,median(sample)/1000])
                if len(pair)==2:
                    pairs.append([ref,calls,n,*pair])
    return pairs


def summary(folder):
    builds = rows(folder/"native.csv")
    compile_us = [[int(b[k+"_us"]) for b in builds] for k in ("full","edit","noop")]
    rate = median(float(x["DMIPS"]) for x in rows(folder/"os-trials.csv"))
    batches = defaultdict(list)
    for row in rows(folder/"search.csv"):
        if row["kernel"] == "query":
            batches[int(row["workers"])].append(int(row["elapsed_us"]))
    concurrent = clients(folder/"clients.csv")
    traffic = []
    for h, group in concurrent.items():
        values = sorted(us for _, _, times in group for us in times)
        p95 = values[(95*len(values)-1)//100]
        traffic.append([h,round(len(values)*1e6/sum(x[1] for x in group),2),round(p95/1000,3)])
    boots = [[int(r["group"]),int(r["round"]),int(r["span_ms"]),int(r["pl_from_start_ms"])]
             for r in rows(folder/"boot-clock.csv")]
    offset = rows(folder/"offset.csv")
    best = min(offset, key=lambda r:int(r["span_ns"]))
    memory = [[float(r[k]) for k in ("fill_mib_s","pl_check_mib_s","ps_check_mib_s","pool_alloc_ms")]
              for r in rows(folder/"memory.csv")]
    links = rows(folder/"links.csv")
    rates = []
    for path in ("private", "lan"):
        samples = [r for r in links if r["path"] == path]
        rates.append([sum(int(r["mib_each_way"]) for r in samples),
                      median(float(r["to_pl_mib_s"]) for r in samples),
                      median(float(r["from_pl_mib_s"]) for r in samples)])
    return {"native":compile_us, "matrix":matrix_values(folder),
            "dmips":round(rate,3), "traffic":traffic,
            "boots":boots, "rates":rates, "memory":memory,
            "offset":[len(offset),int(best["span_ns"]),int(best["pl_minus_ps_ns"])],
            "batch":[[h,round(median(times)/1000,3)] for h,times in batches.items()]}


def generate(folder):
    with redirect_stdout(StringIO()):
        replay(folder)
        data,_,_ = replay_times(folder/"short.csv")
        info = summary(folder)
    assets = ROOT/"assets"
    page = (assets/"short-report.html").read_text(encoding="utf-8")
    body = (assets/"applications-1.0.html").read_text(encoding="utf-8")
    css,rest=body.split("<!-- CONTENT -->")
    markup,js=rest.split("<!-- SCRIPT -->")
    logo = b64encode((assets/"morecore-os.svg").read_bytes()).decode()
    page = page.replace("<title>MoreCore OS · 分段验收计时</title>",
                        "<title>MoreCore OS 1.0.0 · AC880 Pro 实板结果</title>")
    page = page.replace("</style>",css+"</style>").replace('<div class="intro">',markup+'<div class="intro">')
    page = page.replace("<h1>分段压力与重启记录</h1>","<h2>分段压力与重启记录</h2>")
    # Only the reservation options have a minimum duration. The build figures
    # share the layout but must stay legible for every selected budget.
    page = page.replace('querySelectorAll(".slot")','querySelectorAll(".slot[data-min]")')
    page = page.replace("</script>",js+"</script>")
    model = "AC880 Pro　/　hp26yz2　/　26 核　/　164.286 MHz"
    return (page.replace("{{MODEL}}",escape(model)).replace("{{VERSION}}",VERSION)
            .replace("{{BIT}}",BIT).replace("{{MANIFEST}}",MANIFEST).replace("{{LOGO}}",logo)
            .replace("{{TIMES}}",json.dumps(data,separators=(",",":")))
            .replace("{{SUMMARY}}",json.dumps(info,separators=(",",":"))))


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--folder", type=Path, default=BASE)
    args=parser.parse_args()
    content=generate(args.folder)
    with args.output.open("x",encoding="utf-8",newline="\n") as f:
        f.write(content)
