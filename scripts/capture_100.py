#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Regenerate the public 1.0.0 tables from private unmodified board transcripts."""
import argparse
import csv
import json
from pathlib import Path
import re
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory
from shutil import copytree

from mc_cpio import binaries
from platform_evidence import capture
import pl_auto_results
import pl_build_results
import pl_clients_results
import pl_matrix_results
import pl_search_results
import pl_stress_results as stress
from release_100 import VERSION, PLATFORM, BOARD, MANIFEST, BOOT_FILES, PROGRAMS, TOOLS, digest
from replay_100 import BOOT, LINKS, OFFSET, TABLES, MEMORY, application_tests, replay
from score import check


def raw(path):
    return path.read_text(encoding="utf-8-sig")


def boot_configs(load):
    """Check policy in the shipped build outputs, independent of the defconfig."""
    for path,tick,suffix in (("linux32-25.config",25,"-morecore"),
                             ("linux32.config",100,"-morecore"),
                             ("upstream/linux-upstream.config",100,"")):
        rows = set(load("images/"+path).decode("utf-8").splitlines())
        wanted = {"CONFIG_SMP=y", "CONFIG_NR_CPUS=32", "CONFIG_FPU=y", "CONFIG_MMU=y",
                  f"CONFIG_HZ={tick}", f'CONFIG_LOCALVERSION="{suffix}"',
                  "# CONFIG_RTC_HCTOSYS is not set", "# CONFIG_RTC_SYSTOHC is not set"}
        check(wanted <= rows and not rows & {"CONFIG_RTC_HCTOSYS=y","CONFIG_RTC_SYSTOHC=y"},
              "unexpected kernel or automatic RTC use in "+path)
    busybox = set(load("images/busybox.config").decode("utf-8").splitlines())
    check({"CONFIG_DF=y", "# CONFIG_FEATURE_SKIP_ROOTFS is not set"} <= busybox and
          "CONFIG_FEATURE_SKIP_ROOTFS=y" not in busybox, "df hides the root mount")


def boot_images(runtime):
    """Accept either pathlib.Path or zipfile.Path for an unmodified runtime."""
    from hashlib import sha256
    boot_configs(lambda name:(runtime/name).read_bytes())
    for path in ("images/initramfs.cpio.gz","images/upstream/initramfs.cpio.gz",
                 "images/upstream/hp0/initramfs.cpio.gz"):
        entries = list(binaries(runtime/path))
        image = dict(entries)
        check(len(image)==len(entries), "duplicate initramfs entry")
        for name in ("mcgemm", "mcclock", "dhrystone"):
            check(sha256(image["bin/"+name]).hexdigest() == PROGRAMS[name], name)
        check(("VERSION_ID="+VERSION).encode() in image["etc/os-release"].splitlines(), "wrong rootfs")
        check(image["init"].index(b"mcclock boot") < image["init"].index(b"/sbin/mc-init"),
              "clock should precede persistent storage")
        check(("sbin/mc-init" in image)==(path!="images/upstream/initramfs.cpio.gz"),
              "unexpected private storage setup")
        if "sbin/mc-init" in image:
            check(b"mount -o bind /persist/root /root" in image["sbin/mc-init"],"nonpersistent home")
        check(not any(n.startswith(("root/.ssh","etc/dropbear/host","run/ssh/","persist/","etc/shadow"))
                      for n in image), "unexpected user or login state in the ramdisk")


def verify_runtime(runtime):
    check(digest(runtime/"SHA256SUMS") == MANIFEST, "unrecognized runtime")
    boot_images(runtime)
    manifest = {}
    for line in raw(runtime/"SHA256SUMS").splitlines():
        sha, name = line.split("  ", 1)
        check(name not in manifest and digest(runtime/name) == sha, f"wrong runtime file {name}")
        manifest[name] = sha
    check(all(manifest.get(k) == v for k, v in BOOT_FILES.items()), "boot file mismatch")
    info = json.loads(raw(runtime/"implementation.json"))
    check((info["board"], info["version"], info["run"], info["harts"], info["timebase"]) ==
          (BOARD,VERSION,PLATFORM,26,164285714) and info["passed"] and all(info["checks"].values()),
          "runtime, timing or device")
    stress.runtime_tools(runtime)


def apps(runtime, logs, programs, output):
    verify_runtime(runtime)
    status = stress.controller(stress.read(logs/"short/status-a.log"), runtime)
    check(len(status) == 1, "not one guest")
    boot = status[0][0]
    startup, hw = raw(logs/"upgrade.log"), raw(logs/"hardware.log")
    progress = raw(logs/"apps-progress.log")
    check(startup.count("Clock source PS\n")==1 and
          startup.index("Clock source PS\n") < startup.index("PS disk mounted on /persist.") and
          "UPGRADE_OK" in startup and boot in startup and
          all("LOCAL_PASS_"+s in startup for s in ("upstream","morecore")) and
          startup.count("PTE PASS 26 CPUs") == 2 and startup.count("RV32M PASS 26 CPUs") == 3 and
          startup.count("PL GEMM scalar reference PASS") == 2, "standalone boot or upgrade")
    check(all(s in hw for s in ("MoreCore OS 1.0.0", "RV32M PASS 26 CPUs", "FP PASS", "VM PASS",
               "SMP PASS", "HANDOFF PASS 26 CPUs", "resident PL=8192 KiB PS=0 KiB",
               "resident PL=0 KiB PS=8192 KiB", "MC shared PASS 63 MiB checksum=1ae20000",
               "MC disk PASS", "MC private TCP PASS", "MoreCore OS hardware checks PASS",
               "THROUGHPUT_OK")) and hw.count("MC zero PASS 2048 pages") == 2, "hardware probe")
    size, words = map(int, re.findall(r"MC memory PASS (\d+) MiB (\d+) verified words",hw)[-1])
    low, high = map(int, re.findall(r"PS banks low=(\d+) KiB high=(\d+) KiB",hw)[-1])
    local, remote = map(int, re.findall(r"resident PL=(\d+) KiB PS=(\d+) KiB",hw)[-1])
    check(624 <= size <= 768 and words == size*262144 and 0 < low <= 192*1024 and
          0 < high <= 320*1024 and low+high == remote and local+remote == size*1024, "ordinary RAM")
    ssh = raw(logs/"ssh-upgrade.log")
    check(boot in ssh and all(PROGRAMS[name]+"  /bin/"+name in ssh
                             for name in ("mcgemm","mcclock","dhrystone")), "running applications")
    check(boot in progress and progress.strip().endswith("APPS100_OK"), "incomplete applications")
    for name in ("once","reuse","auto","search","clients"):
        path = logs/(name+".log")
        check(digest(path)+"  "+path.name in progress.splitlines(), "application log mismatch")
    for name in ("knn","interactive","mcgemm"):
        check(digest(programs/name)==PROGRAMS[name], "wrong application "+name)
    one, many = (raw(logs/(k+".log")) for k in ("once","reuse"))
    check(pl_matrix_results.identity(one)[1] == boot and
          raw(logs/"auto.log").startswith("PL AUTO boot="+boot+"\n"), "matrix guest")
    pl_matrix_results.paired(one,many,programs/"mcgemm",accept=True,export=output/"gemm.csv")
    pl_auto_results.audit(raw(logs/"auto.log"),programs/"mcgemm",output/"gemm-auto.csv")
    pl_search_results.audit(raw(logs/"search.log"),programs/"knn",output/"search.csv")
    actual, _, queries = pl_clients_results.parse(raw(logs/"clients.log"),programs/"interactive")
    check(actual==boot, "concurrent search guest")
    pl_clients_results.audit(queries)
    write(output/"clients.csv",pl_clients_results.FIELDS,queries)
    capture(output,logs/"throughput.log",runtime/"implementation.json")
    application_tests(output)
    print("Application and hardware evidence PASS")


def write(file, header, rows):
    with file.open("x", newline="", encoding="ascii") as out:
        writer = csv.writer(out,lineterminator="\n")
        writer.writerow(header)
        writer.writerows(rows)


def native(runtime, logs, kit, output):
    paths = [logs/f"pgo-r{i}.log" for i in (1,2,3)]
    check(all(digest(kit/name)==TOOLS[Path(name).name] for name in pl_build_results.TOOLS),
          "wrong native kit")
    pl_build_results.accept(runtime, paths, kit, [logs/"short/status-a.log"],output/"native.csv")
    members = {}
    for file in ("pl-raw.tar","pl-build.tar"):
        with tarfile.open(logs/file) as tar:
            for entry in tar:
                check(entry.isfile() and entry.name not in members and entry.size < 2000000,
                      "invalid build archive")
                members[entry.name] = tar.extractfile(entry).read().decode().splitlines()
    results = members["pgo.verify"]
    expected = {s.split("  ",1)[1]+": OK" for s in raw(kit/"SHA256SUMS").splitlines()}
    check(len(members)==19 and len(results)==len(expected)==2106 and set(results)==expected,
          "kit verification")
    for path in paths:
        master = raw(path).splitlines()
        check(members[path.name]==master and members[path.stem+"/identity.log"]==
              master[:master.index("RUN 1")], "series identity")
        prefix = path.stem+"/run-1/"
        check(members[prefix+"result.log"]==master[master.index("RUN 1")+3:-1], "series result")
        for job, count, links in (("uncached-full",34,2), ("off-edit",1,2), ("off-noop",0,0)):
            tag = f"pl-r1-{job}-j3-O2-order"
            rows = members[prefix+"lua-5.4.8/src/build-"+tag+".log"]
            commands = [s for s in rows if " -c " in s]
            units = [s.split()[-1] for s in commands]
            check(len(set(units))==len(units)==count and
                  all(s.startswith("gcc ") and " -O2 " in s and s.endswith(".c") for s in commands)
                  and (count!=1 or units==["lbaselib.c"]) and
                  sum(" -o lua " in s or " -o luac " in s for s in rows)==links and
                  rows[-1].startswith("WALL tag="+tag+" ") and rows[-1].endswith("status=0")
                  and rows[-1] in master, "compiler or linker commands")
    print("Native logs and compiler invocations PASS")


def offset(text):
    rows = [tuple(map(int,row)) for row in re.findall(
        r"^sample=(\d+) span_ns=(\d+) pl_minus_ps_ns=(-?\d+)$",text,re.M)]
    check(len(rows)==31 and text.count("sample=")==31 and "OFFSET_OK" in text and
          PROGRAMS["clock-offset"] in text, "offset sample count or executable")
    _, span, dt = min(rows,key=lambda r:r[1])
    check(f"best_span_ns={span} pl_minus_ps_ns={dt}" in text.splitlines(), "incorrect PS comparison")
    return rows


def memory_rows(text):
    # stage() also checks payload words, SD file verification and the pool
    # checksum. Here we retain per-tier byte counts instead of page addresses.
    blocks = text.split("ordinary allocation 624 MiB, 8 workers")[1:]
    for i,block in enumerate(blocks,1):
        lines = block.splitlines()
        def speed(index, name, pages):
            match = re.fullmatch(re.escape(name)+rf" {pages} pages (\d+)\.(\d{{3}}) s "
                                 r"(\d+\.\d{2}) MiB/s", lines[index])
            check(match, "unexpected memory rate, page count or time")
            return int(match[1])*1000+int(match[2]),match[3]
        low, high = map(int,re.fullmatch(r"PS banks low=(\d+) KiB high=(\d+) KiB",lines[2]).groups())
        pl, remote = map(int,re.fullmatch(r"resident PL=(\d+) KiB PS=(\d+) KiB",lines[3]).groups())
        check(remote==low+high, "wrong remote page total")
        allocated = re.fullmatch(r"MC allocated 63 MiB offset=0x100000 time=(\d+)\.(\d{3}) s",lines[7])
        pool = re.fullmatch(r"MiB/s PL-fill\+release=(\S+) ARM-invert\+handoff=(\S+) "
                            r"PL-read\+verify=(\S+)",lines[8])
        idle = re.search(r" free=(\d+) KiB ",lines[10])
        loop = re.fullmatch(rf"LOOP {i} elapsed_cs=(\d+) active_cs=\d+",lines[12])
        check(allocated and pool and idle and loop,"missing shared pool test")
        yield (i,pl,low,high,*speed(1,"first touch + fill",159744),
               *speed(4,"local read + check",pl//4),*speed(5,"external read + check",remote//4),
               int(allocated[1])*1000+int(allocated[2]),*pool.groups(),idle[1],int(loop[1])*10000)


def stability(runtime, logs, output):
    folder = logs/"short"
    subprocess.run([sys.executable,"-B",str(Path(__file__).with_name("pl_stress_results.py")),
                    str(runtime),"--directory",str(folder),"--complete","--csv",str(output/"short.csv")],
                   check=True)
    boots = []
    for g in range(1,5):
        values = re.findall(r"^BOOT CLOCK PASS before_persist=1\nCLOCK version=1\.0\.0 "
                            r"before_ms=(\d+) pl_ms=(\d+) after_ms=(\d+)$",
                            raw(folder/f"group{g}.log"),re.M)
        check(len(values)==5, "restart samples")
        for i, (left, clock, right) in enumerate(values,1):
            boots.append((g,i,"PS",int(right)-int(left),int(clock)-int(left),MANIFEST))
    write(output/"boot-clock.csv",BOOT,boots)
    write(output/"offset.csv",OFFSET,offset(raw(logs/"offset.log")))
    write(output/"memory.csv",MEMORY,memory_rows(raw(folder/"memory.log")))
    links = []
    for channel, size, pattern in (("private",4,r"^TRANSFER (\d+) .* PS-to-PL=([.\d]+) PL-to-PS=([.\d]+) MiB/s$"),
                                  ("lan",8,r"^LAN round=(\d+) .* pl_to_pc=([.\d]+) pc_to_pl=([.\d]+)$")):
        for index,a,b in re.findall(pattern,raw(folder/(channel+".log")),re.M):
            links.append((channel,index,size,a,b) if channel=="private" else (channel,index,size,b,a))
    write(output/"links.csv",LINKS,links)


def generate(runtime, logs, programs, kit, dest):
    check(not dest.exists(), "choose a fresh output directory")
    with TemporaryDirectory() as work:
        folder = Path(work)
        apps(runtime,logs,programs,folder)
        native(runtime,logs,kit,folder)
        stability(runtime,logs,folder)
        names = sorted(k+".csv" for k in TABLES)
        (folder/"SHA256SUMS").write_bytes("".join(digest(folder/k)+"  "+k+"\n"
                                                  for k in names).encode("ascii"))
        replay(folder)
        copytree(folder,dest)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    for arg in ("runtime","logs","programs","kit","dest"):
        cli.add_argument(arg,type=Path)
    args = cli.parse_args()
    generate(**vars(args))
