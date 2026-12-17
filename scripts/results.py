#!/usr/bin/env python3
"""Produce an evidence table from a real board run and routed implementation."""
from pathlib import Path
import argparse
import hashlib
import json
import re
import statistics
import subprocess
from tempfile import TemporaryDirectory

from implementation import implementation
from score import TARGET_DMIPS, linux, bare, check
from mulscore import measure
from fdscore import measure as measure_fpu, linux_samples
from evidence import MIN_TRIALS, accept, export

root=Path(__file__).resolve().parents[1]

def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

def probes(text,n):
    """Pair each cycle count with the test that ran and its stopped-hart counters."""
    results={}
    for kind in ("same","spread"):
        pattern=(rf"^DDR verified images/probes-{n}-{kind}\.bin @80000000 [^\n]+\n"
                 rf"PROBE cycles=0x([0-9a-f]{{8}}) PASS\n"
                 rf"ID=4d4302{n:02x} status=4d online=0*{(1<<n)-1:x} [^\n]*L2miss=(\d+)$")
        matches=re.findall(pattern,text,re.M)
        check(len(matches)==1,f"missing or duplicate {kind} private-line result")
        elapsed,misses=matches[0]
        cycles=int(elapsed,16)
        check(cycles>0 and int(misses)>0,"private-line counters")
        results[kind]=dict(cycles=cycles,l2_misses=int(misses))
    return results

def report(name):
    pkg=root/"release"/name
    subprocess.run(["sha256sum","--quiet","-c","SHA256SUMS"],cwd=pkg,check=True)
    info=json.loads((pkg/"implementation.json").read_text())
    n=info["harts"]
    run=info["run"]
    imp=implementation(root/"reports"/run)
    check(imp["passed"] and all(info[k]==v for k,v in imp.items()),"routed report mismatch")
    check(info["bitstream_sha256"]==sha(pkg/"morecore.bit"),"bitstream mismatch")
    def log(suffix):
        return (root/"reports/board"/(name+"-"+suffix+".log")).read_text(errors="replace")
    v=log("verify")
    check(info["bitstream_sha256"] in v,"board bitstream mismatch")
    for tag in ("DDR FULL PASS","M SMP PASS","ISA PASS","RV32M ALL PASS","SHIFTS ALL PASS",
                "MULRATE PASS","SV32 ALIAS PASS","DHRY PASS"):
        check(tag in v and "FAIL" not in v,tag)
    if b"SV32 EXEC PASS" in (pkg/"images/alias.bin").read_bytes():
        check("SV32 EXEC PASS 1024 cross-region loops" in v,"cross-region execution")
    if (pkg/"images"/f"pipe-{n}.bin").exists():
        check("PIPE QEMU ALL PASS" in v,"mixed instruction stream")
    if (pkg/"images"/f"recall-{n}.bin").exists():
        check("RECALL ALL PASS" in v,"dirty victim and remote owner")
    if (pkg/"images"/f"returns-{n}.bin").exists():
        check("RETURNS IRQ ALL PASS" in v,"call stack and timer interrupts")
    fp=v if "FP ORACLE ALL PASS" in v else log("float")
    check("FP ORACLE ALL PASS" in fp and "FAIL" not in fp,"F/D oracle")
    if fp!=v:
        check(sha(pkg/"images"/f"fpboard-{n}-2000.bin") in fp,"FP vectors")
    rate=measure(v)
    clock=float(re.search(r"clock=([.0-9]+) MHz",v)[1])
    check(clock>160 and abs(clock*1e6-info["timebase"])<0.001*info["timebase"],"measured clock")
    raw=list(bare(v,clock*1e6))
    check(len(raw)==1 and raw[0][:3]==(n,3000000,"PASS"),"bare-metal benchmark")
    default=info["default_tick"]
    rows=[]
    logs=[]
    for tick in [default,125-default]:
        t=log(f"h{tick}")
        suffix="-100" if tick==100 else ""
        logs.append(t)
        for marker in (f"Linux qualification, {n} harts, HZ={tick},",
                       f"Online CPUs 0-{n-1}", "FP PASS ilp32d", f"VM PASS {n} CPUs",
                       f"SMP PASS ready={n*2}", "Linux qualification complete",
                       info["bitstream_sha256"], sha(pkg/"images"/f"mc{n}{suffix}.dtb"),
                       sha(pkg/"images/initramfs.cpio.gz"),sha(pkg/"images"/("Image" if tick==100 else "Image-25"))):
            check(marker in t,marker)
        jobs=list(linux(t))
        check(all(j[2]=="PASS" and j[1]==3000000 and j[0] in (n,1) for j in jobs),"unvalidated trial")
        measured=re.findall(r"^PL cycles=\d+ ARM monotonic=[.\d]+ s clock=([.\d]+) MHz$",t,re.M)
        check(len(measured)==1 and float(measured[0])>160 and
              abs(float(measured[0])*1e6/info["timebase"]-1)<0.001,"Linux PL clock")
        walls=re.findall(r"^DHRY PASS [^\n]+\nHost wall ([.\d]+) s, guest exit 0$",t,re.M)
        check(len(walls)==len(jobs) and all(0<j[3]<=float(w)*1.01 for j,w in zip(jobs,walls)),
              "guest intervals or ARM elapsed time")
        multi=[j[5] for j in jobs if j[0]==n]
        single=[j[5] for j in jobs if j[0]==1]
        check(len(multi)==int(re.search(r"(\d+) multicore trials",t)[1]) and single,"incomplete counts")
        low,mid,high=min(multi),statistics.median(multi),max(multi)
        stat=dict(tick=tick,count=len(multi),low=low,mid=mid,high=high,single=statistics.median(single))
        stat["clock_mhz"]=float(measured[0])
        stat["full_dynticks"]=re.search(r"nohz_full=([0-9,-]+)",t)[1] if "nohz_full=" in t else None
        stat["wall_s"]=statistics.median(j[3] for j in jobs if j[0]==n)
        stat["overlap_s"]=statistics.median(j[4] for j in jobs if j[0]==n)
        stat["arm_s"]=statistics.median(float(w) for j,w in zip(jobs,walls) if j[0]==n)
        stat["at_target"]=sum(d>=TARGET_DMIPS for d in multi)
        samples=list(linux_samples(t))
        if samples:
            check(len(samples)==1 and samples[0]["harts"]==n and samples[0]["loops"]==4096,
                  "Linux FMA sample")
            stat["fma"]=samples[0]
        rows.append(stat)
    check(any("FS-PASS\n" in t and f"SMP PASS ready={2*n} AMO={n*1024} CAS={n*1024}" in t for t in logs),"stress")
    check(any(f"CLOCK PASS {n} CPUs over 30 s" in t for t in logs),"clock stress")
    temp=list(map(float,re.findall(r"XADC sample ([.\d]+) degC","\n".join(logs))))
    values={"name":name,"n":n,"run":run,"mhz":clock,"bare":raw[0][-1],"rate":rate,
            "target_dmips":TARGET_DMIPS,"accepted":rows[0]["count"]>=MIN_TRIALS and rows[0]["mid"]>=TARGET_DMIPS,
            "linux":rows,"max_temp_sample":max(temp,default=None),"hardware":info}
    if (pkg/"images"/f"fdrate-{n}-4096.bin").is_file():
        values["fma"]=measure_fpu(v,n)
    if (pkg/"images"/f"probes-{n}-same.bin").is_file():
        values["probes"]=probes(v,n)
    handoff=f"HANDOFF PASS {n} CPUs, {4096*n} messages, {4096*n*64} words"
    values["handoff"]=all(handoff in log for log in logs)
    values["returns"]="RETURNS IRQ ALL PASS" in v
    values["recall"]="RECALL ALL PASS" in v
    values["pipe"]="PIPE QEMU ALL PASS" in v
    return values

def render(v):
    name,n,run,info=v["name"],v["n"],v["run"],v["hardware"]
    winner=v["linux"][0]
    lines=[f"# {n} 核实板验收", "",
        f"运行包 `{name}.zip`。实现 `{run}`，默认 Linux 调度节拍 {winner['tick']} Hz。"
        f"板上实测 CPU 时钟 {v['mhz']:.4f} MHz。Linux 6.6.76 显示 CPU 0–{n-1} 全部在线。", "",
        "| 指标 | 结果 |","|---|---:|",
        f"| 物理核心数 | {n} |", f"| 建立 / 保持时间裕量 | {info['WNS']:+.3f} / {info['WHS']:+.3f} ns |",
        f"| PL DDR3 | 256 MiB，x16，400 MHz |",
        f"| LUT / FF | {info['LUT']:,} / {info['FF']:,} |",
        f"| BRAM36 等效块 / DSP48E1 | {info['BRAM']:g} / {info['DSP']} |",
        f"| 裸机全核 Dhrystone | {v['bare']:.1f} DMIPS |",
        f"| Linux 测试日志中最高 XADC 采样值 | {v['max_temp_sample']:.1f} °C |","",
        "## Linux Dhrystone 2.1","",
        f"验收采用默认 Linux 内核、全部 {n} 个进程同时运行的总分中位数。"
        f"共 {winner['at_target']}/{winner['count']} 轮达到 {TARGET_DMIPS} DMIPS。","",
        "| 节拍 | 全核轮数 | 最低 | 中位 | 最高 | 1 个进程 |","|---|---:|---:|---:|---:|---:|"]
    for r in v["linux"]:
        lines.append(f"| {r['tick']} Hz | {r['count']} | {r['low']:.1f} | {r['mid']:.1f} | {r['high']:.1f} | {r['single']:.1f} |")
    lines.extend(["",f"各项分数单位为 DMIPS。每轮全核共 {n*300:,} 万次，"
        f"按首个开始到最后完成的时间核算。默认配置中位数为 [STM32H743II 的 1027 DMIPS 公开参考值]"
        f"(https://www.st.com/en/microcontrollers-microprocessors/stm32h743ii.html) 的 {winner['mid']/1027:.2f} 倍。"
        "这是跨平台的多核总吞吐比较，单进程成绩单列。两种配置使用同一位流和用户程序。25 Hz 调度节拍更粗，"
        "两种配置的动态节拍 CPU 范围也有差异，因此不能把分差全部归于定时中断频率。","",
        "| 节拍 | nohz_full 范围 | ARM 实测 MHz | 全程秒数 | 全核重叠秒数 | ARM 外部耗时（秒） |",
        "|---|---|---:|---:|---:|---:|"])
    for r in v["linux"]:
        lines.append(f"| {r['tick']} Hz | {r['full_dynticks'] or '无'} | {r['clock_mhz']:.4f} | "
            f"{r['wall_s']:.3f} | {r['overlap_s']:.3f} | {r['arm_s']:.3f} |")
    lines.extend(["","各时间列分别取全核测试的中位数。全核重叠区间从最后一个进程开始到第一个进程结束。"
        "ARM 计时还包括创建进程和控制台传输的时间。计分采用最早开始到最晚结束的全程秒数。",
        "", "## 硬件验证", "", f"- PL DDR 逐字写入回读 256 MiB。RV32M 全核共 {n*11556*8:,} 项结果，移位共 {n*61440:,} 项结果。",
        f"- 原生 F/D 测试每核 66,000 个用例，全核共 {n*66000:,} 个。与 Berkeley SoftFloat 逐条核对结果位和异常标志，并检查各核独立的舍入模式。",
        f"- 乘法吞吐测试使用 8 条独立运算链，每核每周期 {float(re.search(r'([.0-9]+) MUL per',v['rate'])[1]):.4f} 条，全机每秒 {float(re.search(r'([.0-9]+) GMUL/s',v['rate'])[1])*10:.2f} 亿条。",
        f"- Linux 运行 {n*2} 个并行任务，覆盖共享内存、浮点上下文、原子同步、虚拟内存映射、写时复制、环回网络和文件系统重新挂载。","",
        "## 核验文件","",
        "从项目根目录执行 `python3 scripts/evidence.py` 可按[逐核起止时间](measurements/workers.csv)重算[逐轮结果](measurements/trials.csv)。"
        "裸机记录的 tick_hz 为 0，起止时间单位是 CPU 周期。Linux 记录为纳秒。每轮要求所有核有共同运行区间，且每核至少运行两秒。","",
        f"配套本地源码包的 `reports/{run}/` 保存资源、时序、CDC 和 DRC 报告，"
        f"`reports/board/{name}-*.log` 保存板上验收原始记录。","",
        f"位流 SHA-256 为 `{info['bitstream_sha256']}`。",""])
    pos=lines.index("## 核验文件")-1
    if v.get("handoff"):
        lines.insert(pos,f"- 两种内核均通过全核缓存一致性测试。每种配置传递 {n*4096:,} 条消息，逐字核对 {n*4096*64:,} 个 32 位字。")
    if v.get("returns"):
        lines.insert(pos,"- 每核完成 256 轮嵌套调用，核对返回路径和栈指针，所有核心都处理了定时中断。")
    if v.get("pipe"):
        lines.insert(pos,f"- 每核运行 64 组混合整数指令，各重复 16 次，对照 QEMU 的寄存器和内存快照，共校验 {n*16384:,} 字节。")
    if v.get("recall"):
        lines.insert(pos,"- 64 轮同组脏行交叉读写通过。先后核对本核写入的数据和其他核心持有的数据。")
    if v.get("probes"):
        same,spread=(v["probes"][k] for k in ("same","spread"))
        lines.insert(pos,f"- 独立物理页测试中，{n-1} 个核心分别反复读写各自的数据，另一个核心持续触发探测。"
            f"页内偏移相同耗时 {same['cycles']:,} 周期，分散到不同缓存组耗时 {spread['cycles']:,} 周期。"
            f"两次运行的 L2 未命中总数分别为 {same['l2_misses']:,} 和 {spread['l2_misses']:,}。")
    if "fma" in v:
        f=v["fma"]
        lines.insert(pos,f"- {n} 核共享一个硬件浮点单元。混合执行 {f['instructions']:,} 条融合乘加，单、双精度各半，全机 {f['mixed_mflops']:.2f} MFLOPS。一次乘加按两次浮点运算计。")
    for r in v["linux"]:
        if "fma" in r:
            f=r["fma"]
            lines.insert(pos,f"- Linux {r['tick']} Hz 在 {n} 核同时运行同一段混合浮点代码，核对不同初值、舍入模式和异常标志。全机 {f['mixed_mflops']:.2f} MFLOPS。")
    return "\n".join(lines)

if __name__=="__main__":
    p=argparse.ArgumentParser()
    p.add_argument("name")
    p.add_argument("--publish",action="store_true")
    a=p.parse_args()
    v=report(a.name)
    (root/"reports"/(a.name+"-result.json")).write_text(json.dumps(v,indent=2)+"\n")
    if a.publish:
        with TemporaryDirectory(dir=root/"reports") as tmp:
            folder=Path(tmp)
            runs=export(folder,a.name,v,root/"reports/board")
            accept(runs,v["linux"][0]["tick"])
            doc=render(v)
            dest=root/"docs/measurements"
            dest.mkdir(exist_ok=True)
            for file in ("workers.csv","trials.csv"):
                (folder/file).replace(dest/file)
            (root/"docs/RESULTS.md").write_text(doc,encoding="utf-8")
    print(v["name"],v["linux"])
