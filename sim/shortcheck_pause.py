#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Exercise pause requests and stop failures without touching any hardware."""
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
import re
import sys
from tempfile import TemporaryDirectory
from unittest.mock import patch

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root/"board" if (root/"board/shortcheck.py").exists() else root))
import shortcheck


class Fake:
    def __init__(self, marker, request, fail=None):
        self.marker, self.request, self.fail = marker, request, fail
        self.calls = []
        self.round = 0

    def step(self, name):
        self.calls.append(name)
        if self.request == name:
            self.marker.touch()
        if self.fail == name:
            raise RuntimeError("test failure at "+name)

    def guest(self):
        self.step("guest")
        return f"boot{self.round}", "key"

    def run(self, cmd):
        if "dd if=" in cmd:
            self.step("write")
            self.sample = re.search(r"/persist/\.mc-reboot-[a-f0-9]{24}", cmd)[0]
            return "a"*64+"  "+self.sample
        if self.sample not in cmd:
            raise AssertionError("unexpected path")
        if cmd.startswith("rm "):
            self.step("cleanup")
        elif "/proc/net/tcp" in cmd:
            self.step("idle")
        else:
            self.step("digest")
            return self.sample+": OK"

    def stop(self):
        self.step("stop")
        return "MoreCore storage offline"

    def _host(self, *args, **kwargs):
        if args != ("bash", "platform.sh", "fsck") or not kwargs.get("privileged"):
            raise AssertionError("expected filesystem check")
        self.step("fsck")
        return "clean"

    def boot(self, **kwargs):
        if kwargs != dict(tick=25, shared_mib=64, ram_mib=512, lan=True):
            raise AssertionError("boot layout changed")
        self.step("boot")
        self.round += 1
        return "Clock source PS\nPS disk mounted on /persist. SSH public keys enabled.\nMoreCore Linux ready"


def main():
    with TemporaryDirectory(prefix="mc-pause-") as tmp:
        marker = Path(tmp)/"stop"
        checked = 0
        for request in ("before", "write", "idle", "stop", "fsck", "boot", "digest", None):
            marker.unlink(missing_ok=True)
            mc = Fake(marker, request)
            if request == "before":
                marker.touch()
            log = StringIO()
            try:
                with redirect_stdout(log), patch.object(shortcheck, "check_guest", Fake.guest), \
                        patch.object(shortcheck, "Path", side_effect=lambda s: Path(tmp)/Path(s).name):
                    shortcheck.cycle_group(mc, 1, marker)
            except SystemExit as exc:
                if not request or exc.code != 130:
                    raise
            else:
                if request:
                    raise AssertionError("ignored stop file")
            count = 0 if request in ("before", "write", "idle") else 1 if request else 5
            if any(mc.calls.count(op) != count for op in ("stop", "fsck", "boot", "digest")):
                raise AssertionError(f"interrupted a restart {mc.calls}")
            if mc.calls.count("cleanup") != int(request != "before"):
                raise AssertionError(f"sample cleanup {mc.calls}")
            if ("GROUP PASS" in log.getvalue()) != (request is None):
                raise AssertionError("wrong qualification verdict")
            checked += 1
        for failure in ("idle", "stop", "fsck", "boot", "digest"):
            mc = Fake(marker, None, fail=failure)
            try:
                with redirect_stdout(StringIO()), patch.object(shortcheck,"check_guest",Fake.guest), \
                        patch.object(shortcheck, "Path", side_effect=lambda s: Path(tmp)/Path(s).name):
                    shortcheck.cycle_group(mc, 2)
            except RuntimeError as err:
                if str(err) != "test failure at "+failure or mc.calls[-1] != failure:
                    raise
            else:
                raise AssertionError("suppressed cycle failure")
            checked += 1
        print(f"Pause and shutdown safety PASS {checked} cases")


if __name__ == "__main__":
    main()
