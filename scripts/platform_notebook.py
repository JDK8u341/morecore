#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Emit the optional PYNQ control notebook. No credentials or stored results."""
import json
from pathlib import Path


def write_notebook(dest: Path, *, directory="platform", manifest=None):
    if not directory or directory in (".", "..") or any(
            c not in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_." for c in directory):
        raise ValueError("Expected a single release directory name")
    if manifest is not None and (len(manifest) != 64 or any(c not in "0123456789abcdef" for c in manifest)):
        raise ValueError("Expected a SHA-256 manifest digest")
    cells = []

    def add(body, kind="markdown"):
        cell = dict(cell_type=kind, metadata={}, source=body.strip().splitlines(keepends=True))
        if kind == "code":
            cell.update(execution_count=None, outputs=[])
            compile(body.strip(), "MoreCore-OS.ipynb", "exec")
        cells.append(cell)

    add("""
# MoreCore OS

本 Notebook 运行在 ARM 的 PYNQ 中。可在这里查看系统、管理 PL 生命周期和提交计算。
关闭 Notebook 后，PL Linux、SD 存储和网络仍然运行。大块数据通过 HP0 共享内存交换。
""")
    preflight = ""
    if manifest:
        preflight = f"""
from hashlib import sha256
if sha256((release / "SHA256SUMS").read_bytes()).hexdigest() != "{manifest}":
    raise RuntimeError("交付清单与此 Notebook 不匹配，请核对版本和安装目录")
import subprocess
subprocess.run(["sha256sum", "--quiet", "-c", "SHA256SUMS"], cwd=release, check=True)
"""
    add(f"""
from pathlib import Path
import importlib.util
import os

# The Python kernel may run as root while the files belong to the PYNQ user.
base = Path(os.environ.get("MC_RELEASE_ROOT", "/home/xilinx/morecore"))
if not base.is_absolute():
    raise ValueError("MC_RELEASE_ROOT must be an absolute directory")
release = (base / "{directory}").resolve(strict=True)
{preflight}
spec = importlib.util.spec_from_file_location("morecore_os", release / "morecore.py")
morecore_os = importlib.util.module_from_spec(spec)
spec.loader.exec_module(morecore_os)
mc = morecore_os.MoreCore(release)
print(mc.path)
print(mc.info["os"], mc.info["version"], mc.info["board"], mc.n, "harts")
""", "code")
    if directory.startswith("morecore-os-1_1_"):
        add("""
### 系统盘

1.1 使用独立的 `pl-system.ext4`。从 1.0 升级时先在 PYNQ 终端完成 `storage-migrate`。
启动后，`/`、`/persist`、`/root` 共用同一份空间。系统配置、安装的软件和用户数据会保留。
`/tmp`、`/dev/shm` 和 `/run` 使用 RAM。切换回 1.0 只会看到旧盘的数据。无 PS 服务的独立模式仅使用内存。
""")
        add('print(mc.storage())', "code")
    add("""
### 启动

默认连接已运行的 PL。板卡刚上电时，确认已完成公钥和存储配置、PL 空闲后，再取消下一行注释。
`replace=True` 会替换当前 PL 位流并清空 PL 易失内存。已有本版本的空闲位流时使用 `mc.boot()`。
只需 PS 管理链路时使用 `lan=False`。在已停止的 PL 上，`mc.boot(linux="upstream")`
运行原版内核并加载独立驱动。用 `mc.boot(linux="local")` 可仅用 PL 内存启动，无共享存储、SSH 和计算服务。
""")
    add("""
# print(mc.boot(replace=True))
# print(mc.boot(shared_mib=32, ram_mib=512))  # 需要 PS 有足够空闲内存，且硬件支持第二段扩展
# print(mc.boot(linux="upstream"))
# print(mc.boot(linux="local-morecore"))  # 仅用 PL 本地 DDR 和板载 RTC
""", "code")
    add("### 读取实时时钟、内存与挂载点")
    add("""
print(mc.status()["raw"])
guest_version = mc.run("grep '^VERSION_ID=' /etc/os-release").strip()
if guest_version != "VERSION_ID=" + mc.info["version"]:
    raise RuntimeError("PL 正在运行其他版本，请使用对应的管理目录")
print(mc.clock())
print("PS / ARM")
print("".join(line for line in Path("/proc/meminfo").read_text().splitlines(True)
              if line.startswith(("MemTotal:", "MemAvailable:", "CmaFree:"))))
print("PL / RISC-V")
print(mc.run("mcclock && neofetch --no-color && df -h && ip -4 addr"))
print(mc.run("rv32m"))
""", "code")
    add("### PL 本地矩阵测试\n\n数据生成、打包、计算、校验均在 PL 内运行。每次调用都会重新打包两个输入，线程创建与回收另列。")
    add("""
print(mc.run("mcgemm test"))
for n in (104, 416, 512):
    for harts in sorted({max(1, mc.n//2), mc.n}):
        print(mc.run(f"mcgemm {n} {n} {n} {harts} 3"))
""", "code")
    add("""
### 通过原生 C 接口提交计算

ARM 在共享窗口写入输入，RISC-V 线程池原地计算，ARM 检查每个输出。
下面的示例执行两次，分别显示 PL 计算耗时、归还缓存行耗时和包含 ARM 准备与校验的总时间。
""")
    add("""
if mc.memory()["free_kib"] >= 1024:
    result = mc.compute(mib=1, cores=mc.n, rounds=64)
    for item in result["passes"]:
        print(item)
else:
    print("连续池可用空间不足 1 MiB，跳过共享计算。")
""", "code")
    add("""
### 矩阵乘法对照

每个会话运行两次乘法，第二次交换左矩阵的上下半部。ARM 还原行优先输出并逐项核对结果。
下方比较计算时间和每次分摊的总耗时。后者包括启动、打包、交接、计算、还原和关闭，扣除 ARM 参考计算及结果检查。
""")
    add("""
free = mc.memory()["free_kib"]
if mc.info.get("worker") == "sw/mc_matmul.c" and free >= 512:
    n = 416 if free >= 8*13*13 else 256
    print(f"矩阵阶数 {n}")
    for harts in sorted({max(1, mc.n//2), mc.n}):
        row = mc.matrix(n=n, cores=harts)
        calc = (row["compute_ms_1"] + row["compute_ms_2"]) / 2
        print(f'{harts:2d} 核   PL 计算 {calc:7.2f} ms   每次分摊 {row["total_ms"]/2:7.2f} ms   核对 {row["checked"]:,} 项 × 2')
    if free >= 1024:
        batch = mc.matrix(n=104, cores=mc.n, jobs=12)
        print(f'104 阶独立乘法每批 {batch["jobs"]} 对   每次分摊 {batch["ms_per_matrix"]:.3f} ms')
else:
    print("未启用矩阵示例或连续池可用空间不足 512 KiB。")
""", "code")
    add("### 可选的内存与性能测试\n\n先确认没有运行其他负载。大内存测试至少保留 24 MiB 可用内存。")
    add("""
# print(mc.run("mcbuf test && mcbuf 1"))
# print(mc.run("mcmem 300 4", timeout=360))
# print(mc.run("mcmem 624 8", timeout=600))  # 512 MiB 扩展模式
# print(mc.benchmark())
""", "code")
    add("""
### 正常停止

保存工作并先退出 PL 的 SSH 会话。停止时会卸载持久文件系统，等待 PL 停机，再释放 PS 页和共享窗口。
""")
    add("""
# print(mc.stop())
""", "code")
    doc = dict(cells=cells, nbformat=4, nbformat_minor=4,
               metadata={"kernelspec": {"display_name": "Python 3", "language": "python", "name": "python3"}})
    # Keep the generated notebook byte-identical on Windows, Linux and PYNQ.
    dest.write_bytes((json.dumps(doc, ensure_ascii=False, indent=1) + "\n").encode("utf-8"))


if __name__ == "__main__":
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--directory", default="platform", help="directory under ~/morecore")
    parser.add_argument("--manifest", help="pin this notebook to the SHA-256 of SHA256SUMS")
    args = parser.parse_args()
    write_notebook(args.output, directory=args.directory, manifest=args.manifest)
