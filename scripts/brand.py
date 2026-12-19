#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Render the same pixel mark used in MoreCore OS terminals."""
import argparse
from pathlib import Path
import re

root = Path(__file__).resolve().parents[1]
target = root / "assets/morecore-os.svg"


def render():
    pixels = re.findall(r'"([CMo.]+)"', (root / "sw/mc_logo.h").read_text())
    assert len(pixels) == 12 and all(len(r) == 16 for r in pixels)
    result = ['<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 20 20" width="320" height="320" role="img">',
              "  <title>MoreCore OS</title>",
              '  <rect width="20" height="20" rx="4.5" fill="#0B192C"/>']
    for symbol, color in (("C", "#28D6BF"), ("M", "#78B9FF"), ("o", "#FFB94D")):
        path = ""
        for y, row in enumerate(pixels):
            for m in re.finditer(symbol + "+", row):
                n = m.end()-m.start()
                path += f"M{m.start()+2} {y+4}h{n}v1h-{n}z"
        result.append(f'  <path fill="{color}" d="{path}"/>')
    result.append("</svg>")
    return "\n".join(result) + "\n"


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--write", action="store_true")
    args = parser.parse_args()
    if args.write:
        target.parent.mkdir(exist_ok=True)
        target.write_text(render())
    elif target.read_text() != render():
        raise SystemExit("Refresh the release mark with python3 scripts/brand.py --write")
