#!/usr/bin/env python3
"""Run on PYNQ after 'sudo bash run.sh load' and optionally 'sudo bash run.sh test'.

Boots Linux from an idle overlay. Leaves the guest running with no console
client attached. No operation here reloads the FPGA or shuts down ARM.
"""
from pathlib import Path
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import time
from guest import execute

HERE=Path(__file__).resolve().parent

def require(success,what):
    if not success:
        raise RuntimeError(what)

def tool(*cmd):
    output=subprocess.check_output(["./mcctl",*cmd],stdin=subprocess.DEVNULL).decode(errors="replace")
    print(output.rstrip())
    return output

def check(command, *markers, timeout=300):
    print("$ "+command,flush=True)
    start=time.monotonic()
    rc,text=execute(command,timeout=timeout)
    wall=time.monotonic()-start
    print(text,end="" if text.endswith("\n") else "\n")
    print("Host wall %.6f s, guest exit %d"%(wall,rc),flush=True)
    require(rc==0 and all(m in text for m in markers),"guest check failed: "+command)
    return text,wall

def temp():
    try:
        path=Path("/sys/bus/iio/devices/iio:device0")
        val=lambda what: float((path/("in_temp0_"+what)).read_text())
        print("XADC sample %.2f degC"%((val("raw")+val("offset"))*val("scale")/1000),flush=True)
    except (OSError,ValueError):
        print("No XADC temperature sample")

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--tick",type=int,choices=[100,25])
    p.add_argument("--repeat",type=int,default=5)
    p.add_argument("--single",action="store_true")
    p.add_argument("--stress",action="store_true",help="larger memory, FP and VM tests")
    args=p.parse_args()
    require(os.geteuid()==0,"run on PYNQ as root")
    os.chdir(HERE)
    require(1<=args.repeat<=1000,"invalid repeat count")
    subprocess.run(["sha256sum","--quiet","-c","SHA256SUMS"],check=True)
    cores=int(Path("CORES").read_text())
    tick=args.tick or int(Path("DEFAULT_HZ").read_text())
    kernel="Image" if tick==100 else "Image-25"
    print(f"Linux qualification, {cores} harts, HZ={tick}, {args.repeat} multicore trials")
    suffix="-100" if tick==100 else ""
    for item in ("morecore.bit","images/"+kernel,"images/initramfs.cpio.gz",f"images/mc{cores}{suffix}.dtb"):
        print(hashlib.sha256(Path(item).read_bytes()).hexdigest(),item)
    status=tool("status")
    require(f"ID=4d4303{cores:02x} " in status,"missing or incompatible MoreCore overlay")
    require(int(re.search(r"status=([a-f0-9]+)",status)[1],16)&31==1,"guest must be idle")
    temp()
    tool("linux","images",kernel)
    boot=tool("console","120","MoreCore Linux ready")
    require(f"Online CPUs 0-{cores-1}" in boot and "riscv32" in boot,"boot/CPU count")
    state=tool("status")
    require(int(re.search(r"online=([0-9a-f]+)",state)[1],16)==(1<<cores)-1,"online mask")
    mhz=float(re.search(r"clock=([0-9.]+) MHz",tool("clock"))[1])
    hz=json.loads(Path("implementation.json").read_text())["timebase"]
    require(mhz>160 and abs(mhz*1e6-hz)<0.001*hz,"unexpected physical clock")
    check("uname -a; head -n 8 /proc/cpuinfo; cat /sys/devices/system/cpu/online",
          "rv32imafd","sv32",f"0-{cores-1}")
    check("fpcheck","FP PASS ilp32d")
    check("vmcheck",f"VM PASS {cores} CPUs")
    check("smpcheck 64 256",f"SMP PASS ready={2*cores} ")
    check("ip link set lo up && ping -c 2 127.0.0.1","2 packets received")
    if args.stress:
        check(f"clockcheck 30 {hz}",f"CLOCK PASS {cores} CPUs over 30 s",timeout=120)
        out,wall=check(f"fpbench {cores} 4096",f"FMA PASS {cores} CPUs loops=4096",timeout=200)
        ns=int(re.search(r"elapsed_ns=(\d+)",out)[1])
        require(0<ns/1e9<=wall*1.01,"floating-point time exceeds ARM time")
        if cores>1:
            check("handoff 4096",
                  f"HANDOFF PASS {cores} CPUs, {4096*cores} messages, {4096*cores*64} words",
                  timeout=200)
        check("smpcheck 512 1024",f"SMP PASS ready={2*cores} ","FP32/FP64",timeout=340)
        check("for i in 1 2 3 4 5; do vmcheck || exit 1; done",f"VM PASS {cores} CPUs")
        check("dd if=/dev/zero of=/tmp/mc-volume bs=65536 count=128 && "
              "mkfs.ext2 -F /tmp/mc-volume && mount -t ext2 -o loop /tmp/mc-volume /mnt && "
              "cp /bin/busybox /mnt/busybox && sync && umount /mnt && "
              "mount -t ext2 -o loop /tmp/mc-volume /mnt && cmp /mnt/busybox /bin/busybox && "
              "/mnt/busybox echo FS-PASS && umount /mnt && rm /tmp/mc-volume","FS-PASS")
    temp()
    for n in [cores]*args.repeat+([1] if args.single else []):
        out,wall=check(f"dhrystone {n} 3000000",f"DHRY PASS total={n*3000000} ",timeout=350)
        ns=int(re.search(r"elapsed_ns=(\d+)",out)[1])
        require(0<ns/1e9<=wall*1.01,"benchmark exceeds independent ARM time")
        temp()
    check("cat /proc/uptime; head -n 4 /proc/meminfo")
    tool("status")
    print("Linux qualification complete, PL console detached")

if __name__=="__main__":
    try:
        main()
    except (OSError,ValueError,RuntimeError,subprocess.CalledProcessError) as e:
        print("Qualification failed:",e,file=sys.stderr)
        sys.exit(1)
