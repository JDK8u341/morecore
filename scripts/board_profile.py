"""Read the small, non-executable profile shared with the Vivado build."""
import os
from pathlib import Path
import re

root = Path(__file__).resolve().parents[1]
keys = set("BOARD_ID BOARD_MODEL DT_COMPAT PART CLOCK_HZ MIG XDC GP0_BASE "
           "LOCAL_MIB RAM_MIB POOL_MIB DISK_MIB PS_NIC PYNQ_PYTHON".split())
pools = (2, 4, 8, 16, 32, 48, 64)
ram_sizes = (0, 32, 64, 96, 128, 160, 192, 256, 320, 384, 448, 512)


def read_board(name=None):
    name = name or os.environ.get("MC_BOARD", "ac880-pro")
    if not re.fullmatch(r"[a-z0-9][a-z0-9_-]*", name):
        raise ValueError("Invalid MC_BOARD name")
    profile = {}
    for line in (root / "profiles" / (name + ".conf")).read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        k, _, value = line.partition("=")
        if k not in keys or k in profile or not re.fullmatch(r"[a-zA-Z0-9_.,/-]+", value):
            raise ValueError(f"Invalid profile field {k!r}")
        profile[k] = value
    if profile.keys() != keys or profile["BOARD_ID"] != name:
        raise ValueError("Missing board fields or mismatched board name")
    if (profile["LOCAL_MIB"] != "256" or profile["CLOCK_HZ"] != "50000000" or
            profile["PART"] != "xc7z020clg484-2"):
        raise ValueError("Retarget the MIG, clock tree and timing checks for this geometry first")
    for k in ("RAM_MIB", "POOL_MIB", "DISK_MIB"):
        if not re.fullmatch(r"0|[1-9][0-9]{0,4}", profile[k]):
            raise ValueError("Expected a decimal MiB count for " + k)
    if int(profile["RAM_MIB"]) not in ram_sizes or int(profile["POOL_MIB"]) not in pools:
        raise ValueError("Unsupported RAM profile")
    if not 64 <= int(profile["DISK_MIB"]) <= 16384:
        raise ValueError("Unsupported storage capacity")
    if not re.fullmatch(r"0x[4-7][0-9a-fA-F]{3}[02468aAcCeE]000", profile["GP0_BASE"]):
        raise ValueError("Expected an 8 KiB-aligned GP0 address")
    if not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,14}", profile["PS_NIC"]):
        raise ValueError("Invalid ARM network device")
    if not profile["PYNQ_PYTHON"].startswith("/") or ".." in Path(profile["PYNQ_PYTHON"]).parts:
        raise ValueError("Expected an absolute path to PYNQ Python on the ARM")
    for k in ("MIG", "XDC"):
        path = Path(profile[k])
        if path.is_absolute() or ".." in path.parts or not (root / path).resolve().is_relative_to(root):
            raise ValueError("Board input outside this checkout")
    return profile


if __name__ == "__main__":
    for key, value in read_board().items():
        print(f"{key}={value}")
