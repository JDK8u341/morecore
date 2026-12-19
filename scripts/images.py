#!/usr/bin/env python3
"""Build the external initramfs and per-hart-count flattened device trees."""
from pathlib import Path
import subprocess, os, gzip, sys
from board_profile import read_board

root = Path(__file__).resolve().parent.parent
images = Path(os.environ.get("MC_IMAGES", root / "images")).resolve()
platform = os.environ.get("MC_PLATFORM") == "1"
upstream = os.environ.get("MC_UPSTREAM", "")
if upstream not in ("", "local", "hp0"):
    raise SystemExit("MC_UPSTREAM must be local or hp0")
attached = platform or upstream == "hp0"
board = read_board() if platform or upstream else None
if platform and upstream:
    raise SystemExit("Pick platform or upstream")
build = Path(os.environ.get("MC_BUILD", Path.home() / "morecore"))
manifest = [f"dir /{p} 0755 0 0" for p in
            ("bin","sbin","etc","tmp","proc","sys","dev","usr","usr/bin","root","mnt","run","var")]
manifest += [f"file /bin/busybox {images}/busybox 0755 0 0",
             "slink /bin/sh busybox 0777 0 0", f"file /init {root}/sw/init 0755 0 0",
             "nod /dev/console 0600 0 0 c 5 1","nod /dev/null 0666 0 0 c 1 3"]
for prog in ("smpcheck","dhrystone","fpcheck","vmcheck","clockcheck","fpbench","handoff"):
    if (images/prog).exists():
        manifest.append(f"file /bin/{prog} {images}/{prog} 0755 0 0")
if platform or upstream:
    # Without a real-time clock an independent boot would date newly
    # compiled objects in 1970, before all source and header timestamps.
    epoch = int(os.environ.get("SOURCE_DATE_EPOCH", "1797379200"))
    if not (0 <= epoch < (1 << 31)):
        raise ValueError("build epoch outside the supported range")
    (build / "mc-epoch").write_text(f"{epoch}\n")
    manifest += [f"file /etc/morecore-epoch {build}/mc-epoch 0444 0 0",
                 f"file /bin/mcclock {images}/mcclock 0755 0 0",
                 f"file /bin/mcgemm {images}/mcgemm 0755 0 0",
                 "slink /bin/hwclock mcclock 0777 0 0",
                 f"file /bin/ptecheck {images}/ptecheck 0755 0 0",
                 f"file /bin/schedcheck {images}/schedcheck 0755 0 0",
                 f"file /bin/rv32m {images}/rv32m 0755 0 0",
                 f"file /bin/mcfetch {images}/mcfetch 0755 0 0",
                 "slink /bin/neofetch mcfetch 0777 0 0",
                 f"file /etc/os-release {root}/sw/os-release 0644 0 0",
                 f"file /sbin/mc-poweroff {root}/sw/mc-poweroff 0755 0 0"]
if attached:
    manifest += ["dir /persist 0755 0 0", "dir /sysroot 0755 0 0",
                 "dir /home 0755 0 0", "dir /opt 0755 0 0", "dir /var/lib 0755 0 0",
                 "dir /var/log 0755 0 0", "dir /var/cache 0755 0 0", "dir /var/tmp 1777 0 0",
                 "dir /lib 0755 0 0", "dir /srv 0755 0 0", "dir /usr/sbin 0755 0 0",
                 "dir /usr/share 0755 0 0", "dir /usr/local 0755 0 0",
                 "dir /usr/local/bin 0755 0 0", "dir /usr/local/lib 0755 0 0",
                 "dir /usr/local/sbin 0755 0 0", "dir /usr/local/share 0755 0 0",
                 "slink /var/run /run 0777 0 0",
                 f"file /bin/dropbearmulti {images}/dropbearmulti 0755 0 0",
                 f"file /bin/mcworker {images}/mcworker 0755 0 0",
                 f"file /bin/mcbuf {images}/mcbuf 0755 0 0"]
    manifest += [f"file /bin/mcmem {images}/mcmem 0755 0 0",
                 f"file /bin/mcio {images}/mcio 0755 0 0",
                 f"file /bin/mcname {images}/mcname 0755 0 0"]
    manifest += [f"slink /bin/{p} dropbearmulti 0777 0 0"
                 for p in ("dropbear", "dropbearkey", "scp")]
    manifest += [f"file /sbin/{p} {root}/sw/{p} 0755 0 0"
                 for p in ("mc-root", "mc-init", "mc-dhcp")]
if upstream:
    images = images / "upstream"
    manifest.append(f"file /sbin/mc-i2c.ko {images}/mc_i2c.ko 0400 0 0")
    if attached:
        manifest.append(f"file /sbin/mc_platform.ko {images}/mc_platform.ko 0400 0 0")
        images = images / "hp0"
    images.mkdir(parents=True, exist_ok=True)
path = build / "cpio.list"
path.write_text("\n".join(manifest)+"\n")
# gen_init_cpio applies -t to special files only. Normalize regular file
# timestamps in the archive as well, without modifying input executables.
gen = build / ("linux32-25" if platform else "linux32") / "usr/gen_init_cpio"
raw = bytearray(subprocess.check_output([gen, "-t","1",path]))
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
for n in map(int,sys.argv[1:] or (os.environ.get("N",defaults.get("N",26)),)):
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
    if board:
        prefix = root / "profiles" / (board["BOARD_ID"] + ".i2c")
        pins, bus = Path(str(prefix) + ".xdc"), Path(str(prefix) + ".dtsi")
        if pins.is_file() != bus.is_file():
            raise ValueError("PL I2C requires matched pin and device descriptions")
        if bus.is_file():
            dts = dts.replace("    cpus {", bus.read_text() + "    cpus {")
    if upstream == "local":
        model = board["BOARD_MODEL"].replace("_", " ")
        dts = dts.replace('"morecore,ac880";', f'"{board["DT_COMPAT"]}";')
        dts = dts.replace("MoreCore AC880 PL", f"MoreCore {model} PL")
        # The two local kernels share one service-free initramfs.
        # Neither tree exposes the HP0 aperture or any borrowed DDR.
        housekeeping = max(1, (2*n+2)//5)
        args = "panic=0"
        if os.environ.get("MC_TICK_SKEW", "1") == "1":
            args += " skew_tick=1"
        if n > housekeeping:
            args += f" nohz_full={housekeeping}-{n-1}"
        tuned = dts.replace("panic=0", args).replace(
            f'"{board["DT_COMPAT"]}";', f'"{board["DT_COMPAT"]}", "morecore,rv32-smp";')
        for suffix, text in (("-100", dts), ("", tuned)):
            src = images / f"mc{n}{suffix}.dts"
            src.write_text(text)
            subprocess.run(["dtc", "-I", "dts", "-O", "dtb", "-o", src.with_suffix(".dtb"), src], check=True)
        continue
    if attached:
        # RV32 Linux starts at 0x80400000. It removes the first 4 MiB
        # before kernelcore= counts managed memory in mm_init.
        local = int(board["LOCAL_MIB"]) - 4
        policy = " mc_local_first" if platform else ""
        dts = dts.replace("panic=0", f"panic=0 kernelcore={local}M{policy}")
        if platform and os.environ.get("MC_TICK_SKEW", "1") == "1":
            dts = dts.replace("panic=0", "panic=0 skew_tick=1")
        model = board["BOARD_MODEL"].replace("_", " ")
        dts = dts.replace('"morecore,ac880";', f'"{board["DT_COMPAT"]}", "morecore,hp0-system-v2";')
        dts = dts.replace("MoreCore AC880 PL", f"MoreCore {model} PL")
        mib = int(os.environ.get("MC_SHARED_MIB", 32))
        if not 2 <= mib <= 64:
            sys.exit("MC_SHARED_MIB must be between 2 and 64")
        reserved = f'''    reserved-memory {{
        #address-cells = <1>;
        #size-cells = <1>;
        ranges;
        hp0@9c000000 {{
            compatible = "morecore,hp0-v2";
            reg = <0x9c000000 0x{mib << 20:08x}>;
            no-map;
        }};
    }};
'''
        dts = dts.replace("    cpus {", reserved + "    cpus {")
    # Keep normal scheduler balancing. Only suppress ticks on CPUs
    # with a single runnable task, and leave CPU 0 in housekeeping.
    for suffix,housekeeping in (("",max(1,(2*n+2)//5)),("-100",2)):
        if upstream and not suffix:
            continue
        text=dts
        if not upstream and n > housekeeping:
            text=text.replace("panic=0",f"panic=0 nohz_full={housekeeping}-{n-1}")
        src=images/f"mc{n}{suffix}.dts"
        src.write_text(text)
        subprocess.run(["dtc","-I","dts","-O","dtb","-o",src.with_suffix(".dtb"),src],check=True)
print(f"initramfs {len(raw)} bytes -> {len(packed)} bytes, clock {hz} Hz")
if platform:
    for mode in ("local", "hp0"):
        subprocess.run([sys.executable, "-B", __file__, *sys.argv[1:]],
                       env=dict(os.environ, MC_UPSTREAM=mode, MC_PLATFORM="0"), check=True)
