#!/usr/bin/env python3
"""Create a portable PYNQ notebook without credentials or captured output."""
import json
from pathlib import Path
import shutil
from score import TARGET_DMIPS

root = Path(__file__).resolve().parents[1]
dest = root / "release" / "MoreCore"
dest.mkdir(parents=True, exist_ok=True)
shutil.copyfile(root / "board" / "morecore.py", dest / "morecore.py")
cells = []

def add(text, kind="markdown"):
    cell = dict(cell_type=kind, metadata={}, source=text.strip().splitlines(keepends=True))
    if kind == "code":
        cell.update(execution_count=None, outputs=[])
    cells.append(cell)

def code(text):
    add(text, "code")

add("""
# MoreCore · 在 AC880 的 PL 上运行 RISC-V Linux

Notebook 内核运行在 PYNQ 的 ARM 上。`mc.run()` 通过控制台把命令送到 PL 的 Linux。
两边有独立的 CPU、内存和文件系统。关闭 Notebook 不影响已启动的 PL。

默认连接已运行的系统。若 SSH 正在使用 PL 控制台，请先按 **Ctrl + ]** 分离。
""")
code("""
from morecore import MoreCore
mc = MoreCore()
print(mc.path)
print(f"{mc.n} 核 · {mc.info['MHz']:.3f} MHz · 默认内核节拍 {mc.tick} Hz")
""")
add("""
### 首次加载或板子刚刚重启

仅在需要重新配置 FPGA 时去掉下一行的注释并运行。
**这会替换当前 PL 设计并丢弃 PL 内存里的所有文件**。PYNQ 的 ARM 仍在运行。
若当前已是空闲的 MoreCore 位流，可改用 `print(mc.boot())`。
""")
code("""
# print(mc.boot(replace=True))
""")
add("### 查看物理时钟、在线核心和 PL DDR")
code("""
print(mc.status()['raw'])
print(mc.clock())
print(mc.run('uname -a && cat /sys/devices/system/cpu/online && head -8 /proc/cpuinfo && head -4 /proc/meminfo'))
""")
add("### 验证原生浮点、虚拟内存和核间同步")
code("""
print(mc.run('fpcheck && vmcheck && smpcheck 64 256'))
""")
add("""
### 测量 Linux 下的硬件浮点吞吐

每核执行 4096 轮，每轮 64 条单精度和 64 条双精度融合乘加。各进程使用独立初值，轮流选用五种舍入模式。
结果按全机共同计时窗口核算，每条融合乘加按两次运算计。各核心共享一个浮点单元。
""")
code("""
print(mc.run('fpbench'))
""")
add("""
### 跑一轮全核 Dhrystone 2.1

每核运行 300 万次。各进程绑核，同步启动。综合 DMIPS 用总次数除以最早开始到最晚结束的秒数，再除以 1757。
结果包含每个核心的时间戳和校验状态。用 `mc.benchmark(cores=1)` 可单独测试一个进程。
""")
code("""
print(mc.benchmark())
""")
add(f"""
### 复核 {TARGET_DMIPS} DMIPS 验收线

以下可选测试使用当前运行的内核，无需重新加载位流。去掉最后一行的注释后会连续执行 15 轮全核测试。
程序核对每个进程的计时和校验状态，统计最低、中位、最高分及达标轮数。按全核总分中位数判定。
""")
code("""
import subprocess, sys
retest = [sys.executable, "-u", str(mc.path / "retest.py")]
def run_retest():
    with subprocess.Popen(retest, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as proc:
        for line in proc.stdout:
            print(line, end="")
        if proc.wait():
            raise RuntimeError("请核对上方测试结果和板卡状态")
# run_retest()
""")
add("""
### 运行自己的命令或小程序

把命令写在 `mc.run()` 里。PL 系统使用 BusyBox 和 musl。编译程序请使用 RV32IMAFD、ilp32d 和静态链接，禁用 C 扩展。
可用 `mc.put(data, 'demo')` 将少量字节传到 PL 的 `/tmp/demo`，传输后会校验 SHA-256，已有文件不会覆盖。
`mc.get('demo')` 可以读回这个文件。较大程序适合随 initramfs 一起装入。
""")
code("""
print(mc.run("uptime && ls /bin | head"))
""")
add("""
### 关机和下次启动

关闭 PL 系统时在 ARM 终端进入 `cd ~/morecore/current && sudo ./mcctl console`，按回车确认看到 PL 提示符。
仅在 PL 的 shell 里执行 `poweroff -f`。控制台退出后回到 ARM 执行 `sudo ./mcctl stop`。
要再次启动，运行上面的 `print(mc.boot())`。PL 文件系统在内存中，请提前保存文件。
""")
book = dict(cells=cells, metadata=dict(
    kernelspec=dict(display_name="Python 3", language="python", name="python3"),
    language_info=dict(name="python")), nbformat=4, nbformat_minor=4)
(dest / "MoreCore.ipynb").write_text(json.dumps(book, ensure_ascii=False, indent=1)+"\n", encoding="utf-8")
print(dest)
