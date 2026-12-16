#!/usr/bin/env python3
"""Build the external initramfs and per-hart-count flattened device trees."""
from pathlib import Path
import subprocess, os, gzip, sys

root = Path(__file__).resolve().parent.parent
images = root / "images"
build = Path(os.environ.get("MC_BUILD", Path.home() / "morecore"))
manifest = [f"dir /{p} 0755 0 0" for p in
            ("bin","sbin","etc","tmp","proc","sys","dev","usr","usr/bin","root","mnt","run","var")]
manifest += [f"file /bin/busybox {images}/busybox 0755 0 0",
             "slink /bin/sh busybox 0777 0 0", f"file /init {root}/sw/init 0755 0 0",
             "nod /dev/console 0600 0 0 c 5 1","nod /dev/null 0666 0 0 c 1 3"]
for prog in ("smpcheck","dhrystone","fpcheck","vmcheck","clockcheck","fpbench","handoff"):
    if (images/prog).exists():
        manifest.append(f"file /bin/{prog} {images}/{prog} 0755 0 0")
path = build / "cpio.list"
path.write_text("\n".join(manifest)+"\n")
# gen_init_cpio applies -t to special files only. Normalize regular file
# timestamps in the archive as well, without modifying input executables.
raw = bytearray(subprocess.check_output([build/"linux32/usr/gen_init_cpio", "-t","1",path]))
pos = 0
while True:
    assert raw[pos:pos+6] == b"070701"
    size = int(raw[pos+54:pos+62], 16)
    namesize = int(raw[pos+94:pos+102], 16)
    if raw[pos+110:pos+110+namesize] == b"TRAILER!!!\0":
        break
    raw[pos+46:pos+54] = b"00000001"
    pos = ((pos + 110 + namesize + 3) & ~3) + ((size+3) & ~3)
packed = gzip.compress(raw,compresslevel=6,mtime=0)
(images/"initramfs.cpio.gz").write_bytes(packed)
assert len(packed) < 0x1000000
defaults={}
config=root/"BUILD.txt"
if config.is_file():
    for line in config.read_text().splitlines():
        name, _, value=line.partition("=")
        if name in ("N","CORE_HZ") and value.isdigit():
            defaults[name]=int(value)
hz = int(os.environ.get("CORE_HZ",defaults.get("CORE_HZ",166666667)))
dcache = int(os.environ.get("DCACHE_SIZE",8192))
icache = int(os.environ.get("ICACHE_SIZE",4096))
for n in map(int,sys.argv[1:] or (os.environ.get("N",defaults.get("N",28)),)):
    assert 1 <= n <= 32
    nodes = []
    for h in range(n):
        nodes.append(f'''        cpu@{h:x} {{
            device_type = "cpu";
            compatible = "riscv";
            reg = <{h}>;
            status = "okay";
            clock-frequency = <{hz}>;
            riscv,isa = "rv32imafd_zicsr_zifencei";
            mmu-type = "riscv,sv32";
            i-cache-size = <{icache}>;
            d-cache-size = <{dcache}>;
            i-cache-block-size = <64>;
            d-cache-block-size = <64>;
            interrupt-controller {{
                #interrupt-cells = <1>;
                #address-cells = <0>;
                interrupt-controller;
                compatible = "riscv,cpu-intc";
            }};
        }};
''')
    dts = f'''/dts-v1/;
/ {{
    #address-cells = <1>;
    #size-cells = <1>;
    compatible = "morecore,ac880";
    model = "MoreCore AC880 PL {n} x RV32IMAFD";
    chosen {{
        bootargs = "earlycon=sbi console=hvc0 rdinit=/init loglevel=7 panic=0";
        linux,initrd-start = <0x8e000000>;
        linux,initrd-end = <0x{0x8e000000+len(packed):x}>;
    }};
    memory@80000000 {{
        device_type = "memory";
        reg = <0x80000000 0x10000000>;
    }};
    cpus {{
        #address-cells = <1>;
        #size-cells = <0>;
        timebase-frequency = <{hz}>;
{''.join(nodes)}    }};
}};
'''
    # Keep normal scheduler balancing. Only suppress ticks on CPUs
    # with a single runnable task, and leave CPU 0 in housekeeping.
    for suffix,housekeeping in (("",max(1,(2*n+2)//5)),("-100",2)):
        text=dts
        if n > housekeeping:
            text=text.replace("panic=0",f"panic=0 nohz_full={housekeeping}-{n-1}")
        src=images/f"mc{n}{suffix}.dts"
        src.write_text(text)
        subprocess.run(["dtc","-I","dts","-O","dtb","-o",src.with_suffix(".dtb"),src],check=True)
print(f"initramfs {len(raw)} bytes -> {len(packed)} bytes, clock {hz} Hz")
