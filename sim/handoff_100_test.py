#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Recheck the private transition record and reject broken copies. No board I/O."""
import argparse
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
import re
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"scripts"))
from handoff_100 import BOOT, M, RC_ROOT, check_transitions, identity
from release_100 import BOOK_SHA, PROGRAMS
from score import check


def verify(logs, runtime):
    with TemporaryDirectory() as work:
        folder = Path(work)
        (folder/"short").mkdir()
        names = ["rollback-source", "host", "upgrade", "ssh-upgrade", "rollback", "old-ssh",
                 "fresh", "restore", "status-restored", "restored-local", "restored-short",
                 "handoff", "notebook", "offset", "activate", "final-gcc", "login", "final-kit", "short/status-a",
                 "short/private", *(f"short/group{i}" for i in range(1,5))]
        for name in names:
            path = name+".log"
            (folder/path).write_bytes((logs/path).read_bytes())

        def replay():
            with redirect_stdout(StringIO()):
                check_transitions(folder, runtime)

        replay()
        last = identity((folder/"restore.log").read_text(encoding="utf-8-sig"))[0]
        previous = identity((folder/"rollback.log").read_text(encoding="utf-8-sig"))
        changes = [
            ("host", RC_ROOT), ("upgrade", "LOCAL_PASS_upstream"),
            ("upgrade", "LOCAL_PASS_morecore"), ("ssh-upgrade", PROGRAMS["dhrystone"]),
            ("short/group1", "FSCK PASS memory_returned=1"),
            ("short/group2", "BOOT CLOCK PASS before_persist=1"),
            ("short/group3", "GROUP PASS group=3"), ("short/group4", "Source     PS"),
            ("short/private", previous[0], previous[1]), ("rollback", previous[0], previous[1]),
            ("rollback", RC_ROOT), ("old-ssh", M), ("fresh", "ISOLATED_SERVICE_PASS"),
            ("fresh", "REPEAT_SETUP_PRESERVED"), ("fresh", "ORIGINAL_DISK_KEY_MAC_UNCHANGED"),
            ("fresh", "CLEAN_SSH_PASS"), ("restore", "Clock source PS"),
            ("restore", last, previous[0]), ("status-restored", last, previous[1]),
            ("restored-local", "SSH_CHECK_PASS"), ("restored-short", last, previous[0]),
            ("handoff", PROGRAMS["mcclock"]), ("notebook", BOOK_SHA), ("offset", last, previous[0]),
            ("activate", "ACTIVATE_OK"), ("final-gcc", "PL_C_42"),
            ("login", "LOGIN_PASS"), ("final-kit", "C++ 42"), ("final-kit", "cache hit (direct)"),
            ("notebook", "NOTEBOOK_EXAMPLES_PASS"),
        ]
        # Neither an earlier group nor a duplicate of its first guest is a valid predecessor.
        first = re.findall(r"GUEST boot=("+BOOT+r")", (folder/"short/group1.log").read_text())
        changes.extend([("short/group2", first[-1], first[1]),
                        ("short/group1", first[2], first[0])])
        for name, old, *replacement in changes:
            path = folder/(name+".log")
            data = path.read_bytes()
            check(old.encode() in data, "missing handoff fixture "+name)
            path.write_bytes(data.replace(old.encode(),(replacement or ["invalid"])[0].encode()))
            try:
                replay()
            except ValueError:
                pass
            else:
                raise ValueError(f"accepted a damaged {name} log")
            finally:
                path.write_bytes(data)
        replay()
    print(f"PASS original handoff and {len(changes)} rejected transition records")


if __name__=="__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("logs",type=Path)
    cli.add_argument("runtime",type=Path)
    args = cli.parse_args()
    verify(args.logs,args.runtime)
