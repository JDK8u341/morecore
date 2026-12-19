#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exercise the clock checks on a detached copy, without operating the board."""
from contextlib import redirect_stdout
from datetime import datetime, timezone
from io import StringIO
from pathlib import Path
import sys
from unittest.mock import patch

ROOT=Path(__file__).resolve().parents[1]
sys.path[:0]=[str(ROOT/"board"),str(ROOT/"scripts")]
import shortcheck
from release_100 import VERSION


class Guest:
    info={"version":VERSION}
    def __init__(self,now):
        stamp = datetime.fromtimestamp(now/1000, tz=timezone.utc)
        self.body="\n".join(["VERSION_ID="+VERSION, "00000000-0000-4000-8000-000000000001",
                             "1"*64+"  /run/ssh/host.pub", "192.0.2.2", "727000",
                             stamp.strftime("System     %Y-%m-%d %H:%M:%S.%f UTC"),
                             "Source     PS", "RTC        unavailable",
                             "Timebase   riscv_clocksource"])
    def _ready(self):
        pass
    def memory(self):
        return dict(ram_mib=512,pool_mib=64,free_kib=64512)
    def run(self, command):
        if not all(token in command for token in ("test ! -e /run/mc-unsynced", "mcclock",
                                                  "/etc/os-release", "dmesg", "/proc/sys/kernel/random/boot_id")):
            raise AssertionError("incomplete guest probe")
        return self.body


def main():
    before=1797609000000
    count=0
    for distance, duration, old, new, accept in (
        (80,160,"","",True), (-2000,110,"","",True), (2170,170,"","",True),
        (-2001,140,"","",False), (2171,170,"","",False), (80,-1,"","",False),
        (80,5001,"","",False), (80,150,"PS","RTC",False),
        (80,160,"PS","PS (unsynced)",False), (80,160,VERSION,"0.2.0-rc2",False),
        (80,160,"riscv_clocksource","other",False), (80,160,"unavailable","low voltage, invalid date",True)
    ):
        guest=Guest(before+distance)
        if old:
            guest.body=guest.body.replace(old,new)
        with patch.object(shortcheck.time,"time_ns",side_effect=[before*1000000,
                          (before+duration)*1000000]),redirect_stdout(StringIO()) as out:
            try:
                shortcheck.check_guest(guest)
                actual=True
            except RuntimeError:
                actual=False
        if actual!=accept or (actual and f"pl_ms={before+distance} " not in out.getvalue()):
            raise AssertionError((distance,duration,old,new,accept,out.getvalue()))
        count+=1
    print(f"PASS {count} PS clock cases including RTC absence and stale sources")


if __name__=="__main__":
    main()
