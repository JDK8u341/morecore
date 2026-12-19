"""Notebook interface for PYNQ. All commands in run() go to the RISC-V shell.

Run MoreCore("/home/xilinx/morecore/platform") for an OS release.
An imported original notebook continues to use the current symlink. Run with the PYNQ Python environment on the ARM host.
"""
import base64
import gzip
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import secrets
import subprocess


class MoreCore:
    def __init__(self, release=None):
        if release is None:
            local = Path(__file__).resolve().parent
            release = local if (local / "implementation.json").is_file() else "/home/xilinx/morecore/current"
        self.path = Path(release).resolve(strict=True)
        self.info = json.loads((self.path / "implementation.json").read_text())
        self.n = int((self.path / "CORES").read_text())
        self.tick = int((self.path / "DEFAULT_HZ").read_text())
        self.platform = "shared_mib" in self.info
        self._host("bash", "platform.sh" if self.platform else "run.sh", "verify")
        spec = importlib.util.spec_from_file_location("_mc_guest", self.path / "guest.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        self._execute = module.execute

    def _host(self, *args, privileged=False, data=None):
        prefix = ["sudo", "-n"] if privileged and os.geteuid() else []
        return subprocess.check_output(prefix + list(args), cwd=self.path,
                                       input=data, stderr=subprocess.STDOUT).decode(errors="replace")

    def _active(self):
        # Avoid touching GP0 on a different overlay or a blank FPGA.
        from pynq import PL
        name = PL.bitfile_name
        if not name or not Path(name).is_file():
            return False
        state = Path("/sys/class/fpga_manager/fpga0/state").read_text().strip()
        return state == "operating" and (
            hashlib.sha256(Path(name).read_bytes()).hexdigest() == self.info["bitstream_sha256"])

    def status(self):
        if not self._active():
            raise RuntimeError("Load this MoreCore release before attaching to its console")
        text = self._host("./mcctl", "status", privileged=True).strip()
        match = re.search(r"ID=4d4302([\da-f]{2}) status=([\da-f]+) online=([\da-f]+)", text)
        if not match or int(match[1], 16) != self.n:
            raise RuntimeError("Unexpected PL configuration: " + text)
        return dict(state=int(match[2], 16), mask=int(match[3], 16), raw=text)

    def _ready(self):
        info = self.status()
        if info["state"] & 31 != 5 or info["mask"] != (1 << self.n) - 1:
            raise RuntimeError("PL Linux must be running and all CPUs online. " + info["raw"])

    def boot(self, *, replace=False, tick=None, shared_mib=None, lan=True, ram_mib=None,
             linux="morecore"):
        """Explicit operation. Replacing PL discards all guest RAM."""
        if linux not in ("morecore", "upstream", "local", "local-morecore"):
            raise ValueError("linux must be morecore, upstream, local or local-morecore")
        if linux != "morecore":
            if not self.platform or not self.info.get("upstream"):
                raise ValueError("This package lacks the upstream kernel")
            required = 25 if linux == "local-morecore" else 100
            if tick not in (None, required):
                raise ValueError(f"{linux} requires {required} Hz")
            tick = required
            if linux in ("local", "local-morecore"):
                if shared_mib is not None or ram_mib is not None:
                    raise ValueError("The local system has no shared memory")
                log = self._host("bash", "platform.sh", "boot-local" if replace else "start-local",
                                 "morecore" if linux == "local-morecore" else "upstream", privileged=True)
                self._ready()
                return log
        tick = self.tick if tick is None else tick
        if tick not in (25, 100):
            raise ValueError("tick must be 25 or 100")
        if self.platform:
            defaults = self.info.get("defaults", {})
            if shared_mib is None:
                shared_mib = defaults.get("pool_mib", 32)
            if ram_mib is None:
                ram_mib = defaults.get("ram_mib", 192)
            if shared_mib not in self.info["shared_mib"]:
                raise ValueError("Unsupported HP0 pool size")
            if ram_mib not in self.info["ram_mib"]:
                raise ValueError("Unsupported normal RAM size")
            log = self._host("env", f"MC_LINUX={linux}", f"MC_TICK_HZ={tick}", "bash", "platform.sh",
                             "boot" if replace else "start", str(shared_mib),
                             "lan" if lan else "private", str(ram_mib), privileged=True)
            self._ready()
            return log
        if replace:
            print(self._host("bash", "run.sh", "load", privileged=True), end="")
        if self.status()["state"] & 31 != 1:
            raise RuntimeError("Start requires an idle MoreCore overlay")
        image = "Image" if tick == 100 else "Image-25"
        print(self._host("./mcctl", "linux", "images", image, privileged=True), end="")
        log = self._host("./mcctl", "console", "120", "MoreCore Linux ready",
                         privileged=True, data=b"")
        self._ready()
        return log

    def stop(self):
        """Unmount the PS disk, halt the guest and release its DMA pool."""
        if not self.platform:
            raise RuntimeError("Use the original release's shutdown sequence")
        return self._host("bash", "platform.sh", "stop", privileged=True)

    def storage(self):
        """Report the PS filesystem, provisioned image and remaining PS space."""
        if not self.platform:
            raise RuntimeError("An OS platform release is required")
        return self._host("bash", "platform.sh", "storage-info", privileged=True)

    def memory(self):
        """Read current PS memory assignments and HP0 space from the running guest."""
        out = self.run("if test -c /dev/mcshm; then mcbuf status; else echo local; fi").strip()
        if out == "local":
            return dict(ram_mib=0, pool_mib=0, free_kib=0, features=0, irq=0, events=0)
        match = re.search(r"normal=(\d+) MiB HP0=(\d+) MiB free=(\d+) KiB "
                          r"flags=0x([a-f0-9]+) irq=(\d+) events=(\d+)", out)
        if not match:
            raise RuntimeError("Unexpected MC_STATS format: " + out)
        return dict(ram_mib=int(match[1]), pool_mib=int(match[2]), free_kib=int(match[3]),
                    features=int(match[4], 16), irq=int(match[5]), events=int(match[6]))

    def compute(self, mib=4, cores=None, rounds=64):
        """Run and verify two in-place uint32 passes in shared PS memory."""
        if not self.platform:
            raise RuntimeError("An HP0 platform release is required")
        self._ready()
        out = self._host("bash", "platform.sh", "compute", str(mib),
                         str(self.n if cores is None else cores), str(rounds), privileged=True)
        return json.loads(out)

    def matrix(self, n=416, cores=None, *, warm=True, jobs=1):
        """Submit two verified batches of independent signed 16-bit products."""
        if self.info.get("worker") != "sw/mc_matmul.c":
            raise RuntimeError("This kernel does not provide the matrix example")
        harts = self.n if cores is None else int(cores)
        n, jobs = int(n), int(jobs)
        if not 1 <= jobs <= 4096:
            raise ValueError("Use between 1 and 4096 products per batch")
        if not 1 <= harts <= self.n or not 4 <= n <= 1024 or n % 4:
            raise ValueError("Use an online team and a multiple of 4 from 4 to 1024")
        self._ready()
        mode = "team" if warm else "sleep"
        output = self._host("bash", "platform.sh", "matrix", str(n), str(harts), mode, str(jobs),
                            privileged=True)
        spec = importlib.util.spec_from_file_location("_mc_matrix", self.path / "matrixbench.py")
        bench = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(bench)
        row = bench.parse(output, 1, n, mode, harts, jobs)
        del row["trial"]
        row["checked"] = int(row["checked"])
        row["ms_per_matrix"] = float(row["total_ms"])/(2*jobs)
        return {k: float(v) if "_ms" in k else v for k, v in row.items()}

    def run(self, line, timeout=120):
        """Run a command on the PL guest and return its standard console output."""
        self._ready()
        code, out = self._execute(line, timeout=timeout)
        if code:
            raise RuntimeError(f"RISC-V exit {code}\n{out}")
        return out

    def clock(self):
        self._ready()
        return self._host("./mcctl", "clock", privileged=True).strip()

    def benchmark(self, cores=None, runs=3000000):
        cores = self.n if cores is None else int(cores)
        if not 1 <= cores <= self.n or not 1 <= int(runs) <= 10000000:
            raise ValueError("invalid number of workers or iterations")
        return self.run(f"dhrystone {cores} {int(runs)}", timeout=360)

    @staticmethod
    def _name(name):
        if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,79}", name):
            raise ValueError("Use a short file name inside the PL /tmp directory")
        return "/tmp/" + name

    def put(self, data, name):
        """Copy a small bytes object through the console. Never overwrite an existing file."""
        if not isinstance(data, bytes):
            raise TypeError("data must be bytes")
        path = self._name(name)
        sha = hashlib.sha256(data).hexdigest()
        work = "/tmp/mc-upload-" + secrets.token_hex(8)
        self.run(f"test ! -e {path} && mkdir -m 700 {work} && : > {work}/in")
        try:
            if data:
                # Lines are comments in case the transfer is interrupted
                # and any remaining input reaches an interactive shell.
                packed = gzip.compress(data, compresslevel=3, mtime=0) if len(data) > 1020 else data
                unpack = len(packed) + 32 < len(data) * 0.90
                payload = packed if unpack else data
                frames = [b"#" + base64.b64encode(payload[i:i+510]) + b"\n"
                          for i in range(0, len(payload), 510)]
                token = secrets.token_hex(8)
                ready = ("MCDATA" + token).encode()
                timeout = min(86000, 90 + len(data) // 512)
                command = (f"set -e; cd {work}; state=$(stty -g); "
                           "trap 'stty \"$state\"' EXIT; stty -echo; "
                           f"printf '\\nMCDATA%s\\n' {token}; "
                           f"timeout {timeout} head -n {len(frames)} >frames; "
                           "cut -c2- frames | base64 -d" + (" | gzip -dc" if unpack else "") + " >in")
                code, output = self._execute(command, timeout=timeout+30,
                                             _stream=(ready, b"".join(frames)))
                if code:
                    raise RuntimeError(output)
            self.run(f"cd {work} && echo '{sha}  in' | sha256sum -c - && ln -T in {path}")
        finally:
            self.run(f"rm -f {work}/in {work}/frames && rmdir {work}")
        return path

    def get(self, name):
        path = self._name(name)
        out = self.run(f"test -f {path} && sha256sum {path} && base64 {path}", timeout=300)
        checksum, _, encoded = out.partition("\n")
        data = base64.b64decode("".join(encoded.split()), validate=True)
        if hashlib.sha256(data).hexdigest() != checksum.split()[0]:
            raise RuntimeError("File changed or console data lost in transit")
        return data
