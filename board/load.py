"""Load MoreCore using board-local PYNQ Python. No PS reset or flash write."""
import sys
import hashlib
from pathlib import Path
from time import sleep
from pynq import Bitstream

path = Path(sys.argv[1]).resolve(strict=True)
if Path("/sys/module/mcps").exists() or Path("/run/morecore-platform").exists():
    raise RuntimeError("Stop the MoreCore platform before replacing the overlay")
print("Downloading", path.name, hashlib.sha256(path.read_bytes()).hexdigest(), flush=True)
Bitstream(str(path)).download()
sleep(0.25)
if Path("/sys/class/fpga_manager/fpga0/state").read_text().strip() != "operating":
    raise RuntimeError("FPGA manager is not operating")
