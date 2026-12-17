#!/usr/bin/env python3
"""Assemble a PYNQ payload only when the implementation and images agree."""
import argparse
import gzip
import hashlib
import json
from pathlib import Path
import re
import shutil
import struct
import subprocess
from tempfile import TemporaryDirectory
import zipfile
from implementation import implementation

root=Path(__file__).resolve().parents[1]

def require(value, reason):
    if not value:
        raise ValueError(reason)

def digest(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()

def fdt(dtb, *args):
    return subprocess.check_output(["fdtget", *args[:2], dtb, *args[2:]], text=True).strip().split()

def binaries(archive):
    data=gzip.decompress(archive.read_bytes())
    p=0
    while True:
        require(data[p:p+6]==b"070701","invalid newc magic")
        length=int(data[p+54:p+62],16)
        ln=int(data[p+94:p+102],16)
        name=data[p+110:p+109+ln].decode()
        if name=="TRAILER!!!": break
        start=(p+110+ln+3)&~3
        yield name.lstrip("/"),data[start:start+length]
        p=(start+length+3)&~3

def validate_tree(img,n,hz,suffix):
    dtb=img/f"mc{n}{suffix}.dtb"
    cpus=subprocess.check_output(["fdtget","-l",dtb,"/cpus"], text=True).split()
    require(set(cpus)=={f"cpu@{h:x}" for h in range(n)}, "hart IDs")
    for cpu in cpus:
        node="/cpus/"+cpu
        require(fdt(dtb,"-t","u",node,"clock-frequency")==[str(hz)],cpu+" rate")
        require(fdt(dtb,"-t","s",node,"riscv,isa")==["rv32imafd_zicsr_zifencei"],cpu+" ISA")
        require(fdt(dtb,"-t","s",node,"mmu-type")==["riscv,sv32"],cpu+" MMU")
        require(fdt(dtb,"-t","u",node,"reg")==[str(int(cpu[4:],16))],cpu+" hart ID")
    require(fdt(dtb,"-t","x","/memory@80000000","reg")==["80000000","10000000"],"DDR range")
    require(fdt(dtb,"-t","u","/cpus","timebase-frequency")==[str(hz)],"SBI timer rate")
    require(fdt(dtb,"-t","x","/chosen","linux,initrd-start")==["8e000000"],"ramdisk base")
    archive=img/"initramfs.cpio.gz"
    end=0x8e000000+archive.stat().st_size
    require(fdt(dtb,"-t","x","/chosen","linux,initrd-end")==[f"{end:x}"],"ramdisk length")
    k=max(1,(2*n+2)//5) if not suffix else 2
    mask=[a for a in fdt(dtb,"-t","s","/chosen","bootargs") if a.startswith("nohz_full=")]
    require(mask==([f"nohz_full={k}-{n-1}"] if k<n else []),"tickless CPU selection")

def validate(img,n,hz):
    for suffix in ("","-100"):
        validate_tree(img,n,hz,suffix)
    progs=dict(binaries(img/"initramfs.cpio.gz"))
    for exe in ("busybox","dhrystone","smpcheck","fpcheck","vmcheck","clockcheck","fpbench","handoff"):
        body=progs["bin/"+exe]
        require(body[:6]==b"\x7fELF\x01\x01" and struct.unpack_from("<H",body,18)[0]==243,
                exe+" must be a little-endian RV32 executable")
        flags=struct.unpack_from("<I",body,36)[0]
        require(flags&7==4,exe+" needs ilp32d without compressed instructions")
    for suffix,tick in [("",100),("-25",25)]:
        kernel=img/("Image32"+suffix)
        require(b"RISCV" in kernel.read_bytes()[:128], "invalid Linux Image")
        config=(img/("linux32"+suffix+".config")).read_text().splitlines()
        for field in ("SMP","MMU","FPU","32BIT","ARCH_RV32I","HVC_RISCV_SBI","BLK_DEV_INITRD","BINFMT_ELF",
                      "NO_HZ_FULL","VIRT_CPU_ACCOUNTING_GEN"):
            require(f"CONFIG_{field}=y" in config,field)
        require(f"CONFIG_HZ={tick}" in config,"tick mismatch")
        require("CONFIG_RISCV_ISA_C=y" not in config,"kernel requires compressed instructions")
        require(int(next(line.split("=")[1] for line in config if line.startswith("CONFIG_NR_CPUS=")))>=n,"NR_CPUS")

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("run",help="Vivado report and bitstream name")
    p.add_argument("--name",help="unique package directory, defaults to the implementation name")
    p.add_argument("--images",type=Path,default=root/"images")
    p.add_argument("--tick",type=int,choices=[25,100],default=25)
    p.add_argument("--hz",type=int,help="check nominal CPU frequency, in Hz")
    args=p.parse_args()
    run=args.run
    name=args.name or run
    require(all(re.fullmatch(r"[A-Za-z0-9_-]+",s) for s in (name,run)),"invalid package name")
    report=implementation(root/"reports"/run)
    require(report["passed"],"failed implementation checks")
    nominal=report.get("pll_hz",round(1e9/report["period_ns"]))
    if args.hz is None:
        args.hz=nominal
    require(args.hz==nominal and args.hz>160000000,"physical clock")
    n=report["harts"]
    require(1<=n<=32,"unsupported hart count")
    validate(args.images,n,args.hz)
    release=root/"release"
    release.mkdir(exist_ok=True)
    dest=release/name
    require(not dest.exists(),"choose a new name for each build")
    bit=root/"images"/(run+".bit")
    report.update(run=run, bitstream_sha256=digest(bit), timebase=args.hz, default_tick=args.tick)
    with TemporaryDirectory(dir=release) as staging:
        tmp=Path(staging)
        (tmp/"images").mkdir()
        for filename in ("run.sh","mcctl.c","load.py","guest.py","qualify.py","morecore.py","scale.py"):
            shutil.copy2(root/"board"/filename,tmp/filename)
        for filename in ("score.py", "retest.py"):
            shutil.copy2(root/"scripts"/filename,tmp/filename)
        for filename in ("LICENSE","NOTICE"):
            shutil.copy2(root/filename,tmp/filename)
        shutil.copy2(bit,tmp/"morecore.bit")
        (tmp/"CORES").write_text(f"{n}\n")
        (tmp/"DEFAULT_HZ").write_text(f"{args.tick}\n")
        (tmp/"implementation.json").write_text(json.dumps(report,indent=2)+"\n")
        for filename in [f"mc{n}.dtb",f"mc{n}.dts",f"mc{n}-100.dtb",f"mc{n}-100.dts",
                         "Image32","Image32-25","initramfs.cpio.gz",
                         "linux32.config","linux32-25.config","busybox.config",f"smoke{n}.bin",
                         "alias.bin","isa.bin","mcheck.bin",f"mcheck-{n}.bin",f"shifts-{n}.bin",f"pipe-{n}.bin",
                         f"recall-{n}.bin",f"probes-{n}-same.bin",f"probes-{n}-spread.bin",
                         f"returns-{n}.bin",f"fdrate-{n}-4096.bin",
                         f"mulrate-{n}-2048000.bin",f"fpboard-{n}-2000.bin",f"dhry-{n}-3000000.bin"]:
            shutil.copy2(args.images/filename,tmp/"images"/filename.replace("Image32","Image"))
        manifest="".join(f"{digest(item)}  {item.relative_to(tmp).as_posix()}\n"
                         for item in sorted(tmp.rglob("*")) if item.is_file())
        (tmp/"SHA256SUMS").write_text(manifest)
        tmp.rename(dest)
    with zipfile.ZipFile(release/(name+".zip"),"x",zipfile.ZIP_DEFLATED,compresslevel=6) as z:
        for item in sorted(dest.rglob("*")):
            if item.is_file(): z.write(item,item.relative_to(release))
    print(dest,report["bitstream_sha256"])

if __name__=="__main__":
    main()
