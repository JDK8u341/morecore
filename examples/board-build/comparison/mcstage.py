#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""One-shot transfer over the PS-PL private link, coordinated by MoreCore's console."""
import argparse
import hashlib
import importlib.util
import ipaddress
import os
from pathlib import Path
import re
import secrets
import socket
import tempfile
import threading
import time


def digest(path):
    h = hashlib.sha256()
    with Path(path).open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 18), b""):
            h.update(chunk)
    return h.hexdigest()


class Session:
    def __init__(self, platform, work, ps="10.88.0.1", pl="10.88.0.2"):
        self.ps, self.pl = str(ipaddress.IPv4Address(ps)), str(ipaddress.IPv4Address(pl))
        if not re.fullmatch(r"(?:/tmp/mc[a-z0-9_-]*\.[A-Za-z0-9]{6,12}|/persist/mc-apps/[a-zA-Z0-9][a-zA-Z0-9._-]{0,47})", work):
            raise ValueError("use a private directory from mktemp -d /tmp/mcdev.XXXXXXXX")
        self.work = work
        spec = importlib.util.spec_from_file_location("guest", Path(platform) / "guest.py")
        guest = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(guest)
        self.execute = guest.execute

    def run(self, cmd, timeout=600):
        rc, output = self.execute("set -eu; cd " + self.work + "; " + cmd, timeout=timeout)
        if rc:
            raise RuntimeError(f"PL command failed ({rc}): {output[-800:]}")
        return output

    def _exchange(self, cmd, transfer, timeout):
        errors = []
        with socket.socket() as sock:
            # There is no daemon, LAN listener, or network command interpreter.
            sock.bind((self.ps, 0))
            sock.listen(1)
            sock.settimeout(0.5)
            stop = threading.Event()

            def worker():
                try:
                    while not stop.is_set():
                        try:
                            connection, peer = sock.accept()
                        except socket.timeout:
                            continue
                        with connection as c:
                            if peer[0] != self.pl:
                                continue
                            c.settimeout(timeout)
                            transfer(c)
                            return
                except Exception as exc:
                    errors.append(exc)

            thread = threading.Thread(target=worker, daemon=True)
            thread.start()
            try:
                nc = "nc -w " + str(timeout) + " " + self.ps + " " + str(sock.getsockname()[1])
                output = self.run(cmd.replace("@NC@", nc), timeout)
            finally:
                stop.set()
                thread.join(timeout + 1)
            if thread.is_alive():
                raise TimeoutError("transfer stalled")
            if errors:
                raise errors[0]
            return output

    @staticmethod
    def _file(name):
        if not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_.-]*", name):
            raise ValueError("expected a single plain file name")
        return name

    def deploy(self, source, name, timeout=300):
        """Install one binary by verified same-directory rename."""
        name = self._file(name)
        sha = digest(source)
        pending = "push." + secrets.token_hex(8)
        phase = time.monotonic()
        # The hash goes over the trusted console, never over the file socket.
        cmd = (f"umask 077; trap 'rm -f {pending}' EXIT; "
               f"@NC@ </dev/null >{pending}; echo '{sha}  {pending}' | sha256sum -c -; "
               f"chmod 755 {pending}; test ! -d {name}; mv -f {pending} {name}")

        def send(conn):
            with Path(source).open("rb") as f:
                conn.sendfile(f)

        self._exchange(cmd, send, timeout)
        return time.monotonic() - phase

    def put(self, source, name, timeout=300):
        start = time.monotonic()
        name = self._file(name)
        source = Path(source)
        sha = digest(source)
        part = ".put." + secrets.token_hex(8)
        cmd = (f"umask 077; trap 'rm -f {part}' EXIT; "
               f"@NC@ </dev/null >{part}; echo '{sha}  {part}' | sha256sum -c -; "
               f"test ! -d {name}; mv -f {part} {name}")

        def send(c):
            with source.open("rb") as f:
                c.sendfile(f)

        self._exchange(cmd, send, timeout)
        return time.monotonic() - start

    def get(self, name, dest, limit=32 << 20, timeout=300):
        start = time.monotonic()
        name = self._file(name)
        dest = Path(dest)
        cmd = (f"test -f {name} && test ! -L {name} || exit 1; "
               f"sha256sum {name}; @NC@ <{name} >/dev/null")
        with tempfile.NamedTemporaryFile(dir=dest.parent, delete=False) as out:
            tmp = Path(out.name)
            try:
                def receive(c):
                    total = 0
                    while True:
                        block = c.recv(1 << 16)
                        if not block:
                            return
                        total += len(block)
                        if total > limit:
                            raise ValueError("incoming file too large")
                        out.write(block)
                line = self._exchange(cmd, receive, timeout)
                out.flush()
                if line.strip().split() != [digest(tmp), name]:
                    raise ValueError("checksum mismatch")
                out.close()
                os.replace(tmp, dest)
            finally:
                tmp.unlink(missing_ok=True)
        return time.monotonic() - start


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--platform", type=Path, default=Path.home() / "morecore/platform")
    parser.add_argument("--ps", default="10.88.0.1")
    parser.add_argument("--pl", default="10.88.0.2")
    parser.add_argument("work")
    parser.add_argument("op", choices=["put", "get"])
    parser.add_argument("source")
    parser.add_argument("dest")
    args = parser.parse_args()
    session = Session(args.platform, args.work, args.ps, args.pl)
    seconds = getattr(session, args.op)(args.source, args.dest)
    print(f"{args.op} {args.source} {args.dest} {seconds:.3f}s")


if __name__ == "__main__":
    main()
