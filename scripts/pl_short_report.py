#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Generate a self-contained offline view of a published timing CSV."""
import argparse
from base64 import b64encode
from html import escape
import json
from pathlib import Path
from pl_stress_results import replay_times


def render(source, runtime):
    data, bit, manifest = replay_times(source, runtime)
    root = Path(__file__).resolve().parents[1]
    template = (root/"assets/short-report.html").read_text(encoding="utf-8")
    logo = b64encode((root/"assets/morecore-os.svg").read_bytes()).decode()
    meta = json.loads((runtime/"implementation.json").read_text())
    model = f"{meta['board'].upper()}　/　{meta['run']}　/　{meta['harts']} 核　/　{meta['pll_hz']/1e6:.3f} MHz"
    return (template.replace("{{MODEL}}", escape(model)).replace("{{VERSION}}", escape(meta["version"]))
            .replace("{{BIT}}", bit).replace("{{MANIFEST}}", manifest).replace("{{LOGO}}", logo)
            .replace("{{TIMES}}", json.dumps(data, separators=(",", ":"))))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("csv", type=Path)
    parser.add_argument("runtime", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    page = render(args.csv, args.runtime)
    with args.output.open("x", encoding="utf-8", newline="\n") as out:
        out.write(page)
