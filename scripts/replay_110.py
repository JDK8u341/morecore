#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Audit 1.1 storage measurements locally and report only non-identifying data."""
import argparse
import json
import re
import subprocess
import sys
from decimal import Decimal
from pathlib import Path
from statistics import median
from tempfile import TemporaryDirectory

from pl_build_results import accept, audit
from pl_stress_results import CASES, read, replay_times
from release_100 import BIT, TOOLS, digest
from score import check

RUNTIME = "morecore-os-1_1_0-ac880-pro"
RESULTS = Path(__file__).resolve().parents[1]/"docs/measurements/hp26yz2-1.1.0/storage.json"
SPEED = (r"^MC (disk|root) PASS 8 MiB PL O_DIRECT 128 KiB "
         r"write\+fdatasync=([\d.]+) read=([\d.]+) MiB/s \(PS cached\)$")


def scaled(value):
    n = Decimal(value)*100
    check(n > 0 and n == int(n), "invalid speed or time")
    return int(n)


def benchmark(text, version):
    check(f"VERSION_ID={version}" in text.splitlines() and
          "PS normal=512 MiB HP0=64 MiB free=64512 KiB " in text, "wrong version or memory")
    rows = re.split(r"^Trial-([1-3])$", text, flags=re.M)
    check(rows[1::2] == ["1", "2", "3"], "expected three trials")
    out = []
    for trial in rows[2::2]:
        commands = re.findall(r"^exec ([\d.]+)\ngcc ([\d.]+)\nPL native OK$", trial, re.M)
        speed = re.findall(SPEED, trial, re.M)
        check(len(commands) == len(speed) == 1 and speed[0][0] == "disk" and
              trial.count("GEMM PASS m=416 k=416 n=416 workers=26 checked=519168 ") == 1,
              "missing native execution, file test or GEMM check")
        out.append(list(map(scaled, commands[0]+speed[0][1:])))
    return out


def io_pairs(text):
    parts = re.split(r"^Trial-([1-6])$", text, flags=re.M)
    check(parts[1::2] == list("123456"), "expected six paired storage trials")
    out = []
    for index, row in enumerate(parts[2::2]):
        speeds = re.findall(SPEED, row, re.M)
        order = ["root", "disk"] if index % 2 == 0 else ["disk", "root"]
        check([s[0] for s in speeds] == order, "alternate direct and root I/O in each pair")
        out.append([scaled(n) for _, w, r in sorted(speeds) for n in (w, r)])
    return out


def expanded_memory(text):
    """Match the large run and its own bank/verification counts, not the 8 MiB probes."""
    results = list(re.finditer(r"^MC memory PASS (\d+) MiB (\d+) verified words$", text, re.M))
    large = [m for m in results if int(m[1]) > 448]
    check(len(large) == 1, "expected one large memory test")
    sample = large[0]
    size, words = map(int, sample.groups())
    check(size <= 768 and words == size * 262144, "wrong number of verified words")
    records = text[:sample.start()].splitlines()[-5:]
    patterns = (r"first touch \+ fill (\d+) pages .+",
                r"PS banks low=(\d+) KiB high=(\d+) KiB",
                r"resident PL=(\d+) KiB PS=(\d+) KiB",
                r"local read \+ check (\d+) pages .+",
                r"external read \+ check (\d+) pages .+")
    matches = [re.fullmatch(fmt, line) for fmt, line in zip(patterns, records)]
    check(len(matches) == len(patterns) and all(matches), "missing memory bank evidence")
    pages, low, high, local, remote, lp, rp = (
        int(n) for match in matches for n in match.groups())
    check(0 < local <= 256*1024 and 0 < remote <= 512*1024 and
          min(low, high) > 0 and low % 4 == high % 4 == 0 and low+high == remote and
          (lp*4, rp*4) == (local, remote) and pages == lp+rp == size*256,
          "inconsistent memory banks or page totals")
    return size


def capture(runtime, logs):
    """Read only completed logs. Paths, IP addresses, SSH identities and disk hashes stay private."""
    def log(name):
        return read(logs/(name+".log"))

    meta = json.loads((runtime/"implementation.json").read_text())
    check(meta["version"] == "1.1.0" and meta["directory"] == RUNTIME and
          meta["rootfs"] == "overlay" and meta["bitstream_sha256"] == BIT, "wrong payload")
    hardware = log("oscheck-final")
    check("MoreCore OS hardware checks PASS" in hardware and
          "MC shared PASS 63 MiB" in hardware and "PS fabric events during tests" in hardware and
          "MC private TCP PASS" in hardware, "incomplete hardware checks")
    ram = expanded_memory(hardware)
    mounts = {path: int(size) for size, path in re.findall(
        r"^(?:overlay|/dev/mcd0) +(\d+) +\d+ +\d+ +\d+% +(/|/persist|/root)$", hardware, re.M)
    }
    check(set(mounts) == {"/", "/persist", "/root"} and len(set(mounts.values())) == 1,
          "df did not show separate mount names with common capacity")
    migration = log("migrate")
    check(all(x in migration for x in ("pl-data.ext4: OK", "Verified 1.0 clone before resize",
          "IMPORTED_TREE_VERIFIED", "pl-system.ext4 1536 MiB", "pl-data.ext4 512 MiB")),
          "unverified migration")
    full = log("fresh-full")
    check("No space left on device" in full and "100% /" in full and "FULL_PASS" in full and
          "CROSS_BOOT_PASS" in full and "RECLAIM_PASS" in full, "missing full volume recovery")
    check(all(x in log("original-final") for x in
              ("pl-data.ext4: OK", "authorized_keys: OK", "lan.mac: OK")), "old data changed")
    restored = log("lua-official-return")
    check(re.findall(r"^LUA_REBOOT_PASS run=(\d+)$", restored, re.M) == ["1", "2", "3"]
          and restored.count("lua: OK") == restored.count("luac: OK") == 3,
          "missing build products after reboot")
    live = log("checked-live")
    check("PL_LIVE_TREE_PASS" in live.splitlines() and "changed regular files 0" in live
          and "missing 0 permissions/type/owner changes 0 symlink changes 0" in live,
          "the migrated files must still match the pre-upgrade backup")
    with TemporaryDirectory() as temp:
        csv = Path(temp)/"stages.csv"
        subprocess.run([sys.executable, "-B", str(Path(__file__).with_name("pl_stress_results.py")),
                        str(runtime), "--directory", str(logs/"short"), "--complete", "--csv", str(csv)],
                       check=True)
        stages, bit, manifest = replay_times(csv, runtime)
    native = [logs/f"native-{i}.log" for i in range(1, 4)]
    accept(runtime, native, statuses=[logs/"short/status-native.log"])
    times = []
    for path in native:
        text = read(path)
        jobs, profile, runs = audit(text)
        check((jobs, profile, len(runs)) == (3, "order", 1) and
              re.findall(r"^overlay +(\d+) +.+ /$", text, re.M) == [str(mounts["/"])]*2,
              "expected one -j3 overlay build")
        check(re.findall(r"^([0-9a-f]{64})  /.+$", text, re.M) ==
              [TOOLS[k] for k in ("gcc", "cc1", "as", "ld", "make")], "wrong PGO tools")
        times.append([round(x*1e6) for x in runs[0]])
    return dict(version=meta["version"], bitstream_sha256=bit, manifest_sha256=manifest,
                blocks_kib=mounts["/"], memory_mib=ram, native_us=times,
                baseline=benchmark(log("baseline100"), "1.0.0"),
                current=benchmark(log("bench-final"), "1.1.0"),
                paired=io_pairs(log("duel-final")), stages_us=stages)


def render(data):
    """Validate the public structure and regenerate its Markdown without private logs."""
    check(set(data) == {"version", "bitstream_sha256", "manifest_sha256", "blocks_kib", "memory_mib",
                        "native_us", "baseline", "current", "paired", "stages_us"} and
          data["version"] == "1.1.0" and data["bitstream_sha256"] == BIT and
          re.fullmatch("[0-9a-f]{64}", data["manifest_sha256"]), "unexpected public data")
    check(type(data["memory_mib"]) is int and 448 < data["memory_mib"] <= 768 and
          type(data["blocks_kib"]) is int and 1400*1024 <= data["blocks_kib"] <= 1536*1024,
          "capacity out of range")

    def positive(row):
        return isinstance(row, list) and all(type(v) is int and 0 < v < 2**40 for v in row)

    for key, count, cols in (("native_us", 3, 3), ("baseline", 3, 4), ("current", 3, 4), ("paired", 6, 4)):
        rows = data[key]
        check(isinstance(rows, list) and len(rows) == count and all(
            positive(r) and len(r) == cols for r in rows), "invalid "+key)
    stages = data["stages_us"]
    check(set(stages) == set(CASES), "missing stress stages")
    for key, values in stages.items():
        check(positive(values), "invalid durations")
        slack = len(values) if key == "private" else 0
        check((len(values) == 5 if key.startswith("group") else
               sum(values)+slack >= 600000000 > sum(values[:-1])-slack), "short stage "+key)
    old, new, io = ([median(col)/100 for col in zip(*data[k])] for k in ("baseline", "current", "paired"))
    full, edit, noop = [median(col)/1e6 for col in zip(*data["native_us"])]
    check(full <= 1800 and edit <= 60, "native build time exceeds release target")
    boots = [v for n in range(1, 5) for v in stages[f"group{n}"]]
    native = "\n".join(f"| {i} | {a/1e6:.3f} | {b/1e6:.3f} | {c/1e6:.3f} |"
                       for i, (a, b, c) in enumerate(data["native_us"], 1))
    stress = "\n".join(f"| {name} | {len(stages[key])} | {sum(stages[key])/1e6:.2f} |"
                       for key, name in zip(CASES[:4], ("计算", "内存与存储", "PS 私网", "局域网 SSH")))
    return f"""# MoreCore OS 1.1.0 · AC880 Pro 实板验收

26 核 RV32IMAFD，hp26yz2，定制 Linux 6.6.76，25 Hz，512 MiB 普通扩展和 64 MiB 连续池。PL 从 PS 取启动时间。原生编译、文件系统和应用均由 PL 执行。PS 在 SD 上保存独占的 ext4 镜像。

## 文件系统

迁移演练和写满测试在候选版本完成。旧盘 512 MiB 只读，副本扩至 1,536 MiB。交付版将管理控制台历史放在内存中。验收后在运行中的 PL 上与升级前备份逐项核验旧文件内容、目录、权限、属主和链接。独立小测试盘写满后仍能正常停机、重启、读回原文件并释放空间。未在用户盘上制造空间耗尽，也未对真机做断电试验。

交付版根目录、/persist 和 /root 分别显示，容量均为 {data['blocks_kib']:,} KiB，共用同一空间。下表为六轮交替顺序测试中位数，单位 MiB/s。每次写 8 MiB，块长 128 KiB，PL 使用 O_DIRECT。写入计入 fdatasync，回读逐字核对，PS 端允许缓存。

| 位置 | 写入和同步 | 回读 |
| --- | ---: | ---: |
| /persist | {io[0]:.3f} | {io[1]:.3f} |
| / | {io[2]:.3f} | {io[3]:.3f} |

## 应用速度

相同板型和内存设置，每个版本运行三轮。启动 64 次 BusyBox 的耗时中位数从 {old[0]:.2f} 秒变为 {new[0]:.2f} 秒。静态 C 小程序使用持久盘上的 GCC，在 /tmp 内编译，三轮中位数从 {old[1]:.2f} 秒变为 {new[1]:.2f} 秒。两版启动前的缓存状态没有强制统一。

### 在持久盘上原生构建 Lua 5.4.8

原生 PGO GCC 14.3.0 从 /persist 运行。工作副本、临时文件和成品均在 OverlayFS 根内。固定 -O2、make -j3、大文件优先，关闭编译缓存，系统页缓存可复用。计时覆盖 Make 及其子进程，准备源码和验证结果在计时外。每轮全量编译 34 个 C 文件并链接两个程序，编辑后重编一个文件并重新链接，再跑一次无改动构建。核对程序摘要并运行生成的字节码。以下时间单位为秒。

| 轮次 | 全量 | 编辑后 | 无改动 |
| --- | ---: | ---: | ---: |
{native}
| 中位 | {full:.3f} | {edit:.3f} | {noop:.3f} |

生成的程序在重启后通过复核。1.0 已发布的 Lua 成绩使用内存盘，存储条件不同，不能直接当作版本加速比。

## 分段验证

| 阶段 | 次数 | 累计活动秒数 |
| --- | ---: | ---: |
{stress}

局域网与私网同时测试。另做 20 次正常停机、离线只读检查和重启，每次确认 7 个持久路径、3 个易失路径、随机样本、SSH 身份、时钟与内存归还。单轮中位 {median(boots)/1e6:.2f} 秒，最慢 {max(boots)/1e6:.2f} 秒。硬件检查通过 {data['memory_mib']} MiB 普通内存、63 MiB 连续分配、双向 TCP、矩阵与硬件中断测试。分段测试不代表长期连续运行或突然掉电的可靠性。

运行包 SHA-256 清单摘要为 `{data['manifest_sha256']}`。使用源码中 scripts/replay_110.py 和完整包的 measurements.json 可以复算本表。公开数据只用于复算，重新验收需实板和完整原始日志。
"""


def chart(data):
    """Only the validated public timing table and checked-in assets are embedded."""
    render(data)
    assets = Path(__file__).resolve().parents[1]/"assets"
    template = (assets/"storage-1.1.html").read_text(encoding="utf-8")
    logo = (assets/"morecore-os.svg").read_text(encoding="utf-8").strip()
    check(template.count("__LOGO__") == template.count("__SAMPLES__") == 1,
          "unexpected 1.1 chart template")
    payload = json.dumps(data, sort_keys=True, separators=(",", ":"))
    return template.replace("__LOGO__", logo).replace("__SAMPLES__", payload)


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("data", type=Path, nargs="?", default=RESULTS)
    cli.add_argument("--capture", nargs=2, type=Path, metavar=("RUNTIME", "LOGS"))
    cli.add_argument("--runtime", type=Path, help="also check the extracted runtime manifest")
    cli.add_argument("--html", type=Path, help="write a new standalone offline report")
    args = cli.parse_args()
    data = capture(*args.capture) if args.capture else json.loads(args.data.read_bytes())
    report = render(data)
    if args.runtime:
        check(digest(args.runtime/"SHA256SUMS") == data["manifest_sha256"], "wrong runtime")
    if args.capture:
        args.data.parent.mkdir(parents=True, exist_ok=True)
        with args.data.open("x", encoding="utf-8", newline="\n") as out:
            out.write(json.dumps(data, indent=2, sort_keys=True)+"\n")
    if args.html:
        with args.html.open("x", encoding="utf-8", newline="\n") as out:
            out.write(chart(data))
    print(report, end="")
