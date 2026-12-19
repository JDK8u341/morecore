# 原版独立 PL Linux 的复建、上板和验收

MoreCore OS 双系统版本请使用[平台构建与移植](PORTING.md)。如果 PS 的 `mcps` 模块已加载，必须先从对应运行包执行 `sudo bash platform.sh stop`，再使用本页的原版加载流程。

## 准备

用 Git 检出项目或解压本地生成的 `src-*.zip`，在空目录复建。核数和频率见 `BUILD.txt`。设备为 XC7Z020CLG484-2。实测使用 Windows 上的 Vivado 2026.1 和 WSL 2 Ubuntu 22.04。Vivado 需安装 7 系列、Zynq-7000、MIG 和 Processing System 7 支持。Windows 和 WSL 共用项目目录，工具路径可按本机调整。

WSL 的 `scripts/env.sh` 使用 `riscv64-unknown-linux-gnu-` 前缀。已测 Xuantie-900 Linux V3.0.2 GCC 14.1.1，放在 `/opt/toolchain/Xuantie-900-gcc-linux-*/bin`。RV32 的 libgcc 来自支持 rv32imfd/ilp32d 的 `riscv64-unknown-elf-gcc` 多库工具链。需准备 make、gcc、g++、binutils、bison、flex、bc、libssl-dev、libelf-dev、libncurses-dev、rsync、perl、python3、patch、curl、xz-utils、cpio、gzip、bzip2、device-tree-compiler、qemu-user、iverilog、verilator。实测 Verilator 4.038。编译器和 Vivado 本身不随项目打包。

`scripts/sources.tsv` 固定 Linux 6.6.76、musl 1.2.5、BusyBox 1.36.1、riscv-tests 与 Berkeley SoftFloat 的归档和 SHA-256。本地 `sources/` 可选配对应源码包。可用 `MC_MIRROR` 指向该目录。缺失的归档由 `scripts/fetch.sh` 下载并校验。依赖保留各自的许可证和版权声明。Dhrystone 的移植代码和许可证位于 `sw/dhry/`。

## 构建 RISC-V 镜像

在 WSL 的项目根目录执行。以下从 BUILD.txt 读取与位流相同的核心数和时钟。编译和仿真的临时目录要放在 WSL 本地文件系统，路径避免空格。不同实验使用不同 MC_BUILD。

```bash
export MC_BUILD=$HOME/morecore-rebuild
export MC_MIRROR="$PWD/sources"
export N=$(sed -n 's/^N=\([0-9]*\)$/\1/p' BUILD.txt)
export CORE_HZ=$(sed -n 's/^CORE_HZ=\([0-9]*\)$/\1/p' BUILD.txt)
export JOBS=2
FP_ROUNDS=50000 bash scripts/rebuild.sh
N=$N KERNEL=Image32-25 CYCLES=2200000000 bash scripts/boot_sim.sh
```

脚本构建内核、musl、BusyBox、硬浮点用户程序、Dhrystone、裸机测试和 DTB。Linux 支持最多 32 核，设备树决定实际在线数量。运行包默认使用 `Image32-25`，由 `sw/hz25.patch` 加入 25 Hz 选项。调度节拍更粗，可能影响交互延迟。要验证 100 Hz 内核，可将上方仿真命令的 `KERNEL` 改为 `Image32`。两套内核使用相同的时钟源、timebase-frequency 和基准计时方式。

若只需构建实板镜像，使用 `SIM=0 bash scripts/rebuild.sh` 并跳过 `boot_sim.sh`。全核 RTL 启动仿真一般需要数小时。完整构建后用 `"$MC_BUILD/fptest/Vmc_fpu" 1000000` 可复测长浮点对照，包含随机运算、边界值及保留指令编码。

`sw/rv32-vtime.patch` 为本项目的 RV32 配置启用 Linux 通用虚拟 CPU 时间记账，以支持 `CONFIG_NO_HZ_FULL`。这是本地内核改动。RISC-V 架构代码没有直接读写这些任务计时字段，通用 vtime 代码使用序列计数器保护并发读取。升级内核时需要重新核查这一点。两套内核均保留调度器负载均衡、内核定时器和全部在线 CPU。指定的 CPU 只有在满足内核条件时才停止周期节拍，例如仅运行一个用户任务时。

运行包将 `Image-25` 与 `mcN.dtb` 配对，保留前约 40% 的 CPU 承担常规系统工作。`Image` 与 `mcN-100.dtb` 配对，保留前两个 CPU。其余 CPU 使用 `nohz_full`。N 为实际核数。可在 PL 检查 `cat /proc/cmdline`、`cat /sys/devices/system/cpu/nohz_full` 和 `cat /proc/interrupts`。

完整启动仿真用 Verilator 运行 CPU、缓存和 Linux。外部内存采用按整行应答的同步模型。另用 Icarus Verilog 的 `bash scripts/bridge_test.sh` 检查 GP0 分页、异步时钟、MIG 用户口的命令与写数据独立背压、脏行逐字回写与读回、双核启动、读突发结束标志缺失时的错误报告。可在设置 `VIVADO_VERILOG` 后用 `SIM_DSP=1 bash scripts/bridge_test.sh` 覆盖 DSP48E1 原语。使用 `bash scripts/ui_proof.sh` 运行 Yosys 时序归纳证明。模型允许两个通道分别停顿，假定每个已接受的读命令按序返回一拍数据。另有读写均完成的覆盖测试。真实 MIG、布线和物理存储须在板上复测。

`bash scripts/logic_test.sh` 验证 ALU、33 位整数乘法和 53 位浮点尾数乘法。指定 `VIVADO_VERILOG` 为 Vivado 的 `data/verilog/src` 目录后，同时测试 DSP48E1 原语与行为模型。`MUL_VECTORS` 与 `FP_PRODUCT_VECTORS` 分别设置随机输入数量。

`bash scripts/div_test.sh` 先让八个请求端竞争一个整数除法器，随机暂停接收，核对每个结果和对应的请求端。设置相同的 `VIVADO_VERILOG` 后会用 DSP48E1 原语模型重复测试。最后用 Verilator 将有符号和无符号除法、余数、溢出和除零结果逐条与软件参考值比对。

`bash scripts/valid_proof.sh` 用 Yosys 验证每核取指缓存及数据 TLB 的有效位。归纳证明假定复位从清空开始，清空期间不写新标记，允许随时重新清空。整机仿真同时检查写入时序与一个 64 位参考向量。独立的 `sim/valid_tb.sv` 对两种读口进行一百万组比较。

运行 `source scripts/env.sh` 后，可用 `"$B/bin/mc-gcc" -O2 hello.c -o hello` 交叉编译独立程序。工具会选择 RV32IMAFD、ilp32d 和静态 musl。用 `qemu-riscv32 ./hello` 做基本软件检查，再通过 Notebook 的 `mc.put()` 传入 PL 内存，例如 `mc.put(open('hello','rb').read(), 'hello')` 和 `print(mc.run('chmod 755 /tmp/hello && /tmp/hello'))`。上传时，ARM 先等待 PL 终端关闭回显，再流式发送 Base64 数据。可压缩的文件会自动使用 gzip。PL 核对解压后内容的 SHA-256，再通过硬链接创建目标文件，已有文件不会被替换。该路径适合小程序。传入较大程序可在 `scripts/images.py` 的文件列表中添加文件，再重建 initramfs 和 DTB。

## 生成硬件

从开发板提供的 `ch32_ac880_ddr_test` 工程导入 `mig_b.prj`，脚本支持传文件路径或父目录。它只接受 SHA-256 与已验证配置一致的文件，已有文件不覆盖。该文件、Vivado 生成的 IP 和厂商原始资料不进入 Git。构建 Linux 和 RTL 仿真无需 MIG。若要检查 DSP48E1 原语模型，可将 `VIVADO_VERILOG` 设置成 Vivado 安装目录下的 `data/verilog/src` 路径并执行 `bash scripts/logic_test.sh`。脚本同时检查加减、比较、位运算和 33 位乘法的连续输入与暂停行为。可设置 `MUL_VECTORS=500000` 进行长随机测试，另加 196 组边界组合。

```bash
python3 scripts/import_mig.py /path/to/ch32_ac880_ddr_test
```

在 Vivado 2026.1 命令行或已设置 Vivado 环境的 PowerShell 中执行。首次生成 IP 时请用独立的新工作目录，避免覆盖现有项目。

```powershell
$harts = ((Select-String -Path BUILD.txt -Pattern '^N=[0-9]+$').Line -split '=')[1]
vivado -mode batch -source board/ip.tcl
if ($LASTEXITCODE -ne 0) {throw "IP generation failed"}
wsl.exe -d Ubuntu-22.04 -- python3 scripts/check_mig.py
if ($LASTEXITCODE -ne 0) {throw "MIG verification failed"}
vivado -mode batch -source board/build.tcl -tclargs $harts rebuilt
```

`ip.tcl` 在 `build/vivado_n/` 下生成原生用户接口，保留原配置文件。检查脚本对比生成的 MIG 配置、RTL 参数、端口位宽和顶层连线。

`build.tcl` 在 `build/运行名/source` 冻结该次综合的 RTL、Tcl、约束和 MIG 配置。顶层包括 PS、GP0、时钟、MIG 和全部处理器。布线完成后生成 `reports/运行名`，建立或保持时间为负时不生成交付位流。在 WSL 中复核并打包。

每次重新布线可能得到不同的最高通过频率。`pll_sweep.txt` 包含实际测试过的参数和余量，`pll.txt` 的前四项为最终倍频、输入分频、输出分频和 CPU 时基（Hz）。以下命令按该次实现重新生成 DTB。检查脚本同时核对 DDR 内部 800 MHz 参考、400 MHz 存储时钟和 100 MHz 用户接口。

```bash
python3 scripts/implementation.py reports/rebuilt
export CORE_HZ=$(awk '{print $4}' reports/rebuilt/pll.txt)
python3 scripts/images.py "$N"
python3 scripts/package.py rebuilt --name retest --tick 25 --hz "$CORE_HZ"
bash release/retest/run.sh verify
```

打包时逐一检查两份设备树中的 hart ID、时钟频率、指令集和 Sv32 标记，核对定时器频率、内核节拍和用户程序的 ilp32d ABI。默认从实现报告取得工作频率。给出 `--hz` 时，该数值还必须与硬件一致。重新实现可能因 Vivado 版本、布局与时间戳得到不同位流和时序。每次重建都应复核本次报告。

## 板上验收

运行 `python3 scripts/notebook.py` 会生成 `release/MoreCore/` 供 Jupyter 使用。通过 SSH 把运行包传给 PYNQ 后在 ARM 上解压。下面操作会重配 PL 并写遍 256 MiB PL DDR。仅用于准备好替换当前 PL 内容的场景。无需更改 PS 启动配置或重启 PYNQ。

```bash
cd ~/morecore/retest
set -eo pipefail
sudo bash run.sh load
sha256sum morecore.bit | tee retest-verify.log
sudo bash run.sh test | tee -a retest-verify.log
sudo python3 -u qualify.py --tick 25 --repeat 15 --stress --single | tee retest-h25.log
```

测试完成后 PL Linux 保持运行。通过 `sudo python3 guest.py 'uname -a'` 执行单条命令，或用 `sudo ./mcctl console` 连接。测 100 Hz 时，先在 PL 内正常关机，待 ARM 控制台退出后在 ARM 上执行 `sudo ./mcctl stop`，接着运行 `sudo python3 -u qualify.py --tick 100 --repeat 15 --stress --single | tee retest-h100.log`。将这三份日志复制到电脑项目的 `reports/board/`。

`--stress` 运行 `handoff 4096`，每个处理器绑定一个线程。每轮每核写入四个缓存行，在另一条缓存行上发布序号，接收核逐字核验后确认。下一轮更换接收核，让每个核心都向其余所有核心发送消息。各线程缓冲区相距 4 KiB，在私有数据缓存中使用相同组索引。发布使用 release 语义，接收使用 acquire 语义，校验数值取决于源核、轮次与字偏移。

`--stress` 还包含 30 秒的 `clockcheck`。每个核心上的工作进程反复读取本线程和相邻进程的 CPU 时间、原始单调时钟与 RV32 的 `rdtimeh/rdtime`。测试检查读数单调性、CPU 绑定和经过时间，要求每核都观察到硬件时钟低 32 位回绕。在 PL 上可用 `clockcheck 30` 单独执行。程序从运行中设备树读取时基。第二个参数可指定预期 Hz，数值不同则立即报错。物理频率另外用 ARM 单调时钟和 PL 周期计数器交叉测量。

## 在运行中复测

ARM 上的 `retest.py` 连接已经运行的 PL Linux，不装载位流或重启系统。先分离其他控制台并停止占用 PL 的任务。程序检查位流、在线掩码与实测时钟，打印内核版本及启动参数，验证每轮的校验结果、计时和重叠区间。以下命令会保存每个进程的时间戳。把日志传回电脑后可用 `python3 scripts/score.py retest-live.log` 独立复核。

```bash
cd ~/morecore/current
set -o pipefail
sudo env XILINX_XRT=/usr /usr/local/share/pynq-venv/bin/python -u retest.py --raw | tee retest-live.log
```

## 观察多核扩展

PL Linux 运行期间可改变并发工作进程数，保持物理核数、频率、镜像和调度参数不变。在 ARM 的运行包目录中执行下列命令，先从其他 PL 控制台分离。

```bash
sudo env XILINX_XRT=/usr /usr/local/share/pynq-venv/bin/python -u scale.py --repeat 3 | tee scale.log
```

可在命令末尾、管道前列出进程数。复测[并发曲线](SCALING.md)时使用 `--repeat 3 1 4 8 12 16 17 18 19 20 22 24 26`。每个进程绑定一个 CPU，并运行 300 万次 Dhrystone。偶数轮反向测试。ARM 在任务运行期间读取共享控制器的调试寄存器，每次取 24,000 个时间样本。将日志传回项目目录后执行以下命令。

```bash
python3 scripts/scaling.py scale.log --csv scale.csv
```

脚本复核每个进程的起止时间、任务重叠区间、工作量和各类采样总数，再按并发数报告中位数。`busy` 是共享控制器处于选择请求状态（PICK）以外的采样占比。`refill` 是其中等待缓存行操作的状态，`wait_div` 用于识别旧版全局除法等待状态。这两个百分数均以总样本数为分母。采用分组除法器后，等待除法的时间不再计入共享控制器的 `wait_div`。这些数值只能描述各状态占用时间，无法直接代表 CPU 利用率、请求次数或某一项优化的加速比。L2 未命中数以同一采样窗口内的每百万个 PL 周期计。

## 独立核算

在 WSL 对板上原始日志执行以下命令，调整名称以对应版本。

```bash
b=reports/board/retest   # 日志以 retest-verify.log、retest-h100.log 和 retest-h25.log 命名
python3 scripts/score.py --require 1027 --clock "$b-verify.log" --csv /tmp/mc.csv \
  "$b-verify.log" "$b-h100.log" "$b-h25.log"
python3 scripts/mulscore.py "$b-verify.log"
python3 scripts/fdscore.py "$b-verify.log"
```

上述 `--require 1027` 逐轮对照 STM32H743II 的公开参考值。项目验收另按默认节拍下全核 Linux 的总分中位数判定，目标为 **2000 DMIPS**。裸机、单进程和另一个节拍的成绩分别统计。保留每轮结果，同时报告达到目标的轮数。

当运行包、实现报告、两种节拍和裸机日志齐备时，执行 `python3 scripts/results.py retest --publish`。脚本核对固件 SHA-256、时钟、ARM 实测耗时和完整验收记录，按每轮每个 CPU 的起止时间复算。默认节拍下至少完成 15 轮全核测试且中位数达到 2000 DMIPS 后才更新 `docs/RESULTS.md` 和 `docs/measurements/` 内的两张数字表。任何机器都可用 Python 3 复核这些表，无需 Vivado 或开发板。

```bash
python3 scripts/evidence.py --accept 25
```

脚本检查每个进程的 CPU 编号、最终校验、共同运行区间和时长。每个进程的计时必须至少两秒，所有处理器必须有共同重叠区间。Linux 用 CLOCK_MONOTONIC_RAW，ARM 同时记录外部时间。裸机按 PL 周期计数并用 ARM 实测频率换算。多核分数使用完整的墙钟跨度，单线程、裸机和 Linux 结果分列。基准程序显示到小数点后三位时截断，脚本依据原始时间戳复算并四舍五入。

### Dhrystone 的内联与字符串选项

`scripts/bench.sh` 分开编译 Dhrystone 2.1 的两个源文件，使用 `-O3 -fno-inline -fno-lto -fno-ipa-cp -fno-ipa-icf -fno-ipa-sra -mrelax -fno-builtin-strcmp`。链接启用 RISC-V 松弛，裸机另关闭全局指针 gp 的松弛，支持每核独立搬移。禁用函数内联后，GCC 仍可以将常量字符串的 `strcpy` 展开为读写指令。系统版链接 `sw/dhry/strings.S` 的通用 RV32 字符串实现。对齐的 `strcmp` 每次读取一个字并检查结束符。用 `bash scripts/string_test.sh` 在 QEMU 下检查长度、对齐、字节值和保护页边界。

完成系统软件构建后，将 `MC_BUILD` 指向同一套构建目录。在 WSL 或 Linux 上用下列命令重建、比对压缩镜像内的程序并检查反汇编。输出目录必须尚不存在。每个 Linux 版本都检查 `Proc_1…8`、`Func_1…3` 的独立调用以及 `Func_2` 到 `strcmp` 的调用。两个 `-fno-builtin` 版本还要求 `dhry` 内保留四处 `strcpy` 静态调用点，其中包含初始化和未执行分支。

```sh
bash scripts/dhry_check.sh "$runtime/images/initramfs.cpio.gz" "$build"
```

将生成的 `dhrystone-musl`、`dhrystone-asm`、`dhrystone-builtin` 复制到 PL 空闲的 `/tmp/controls` 并授予执行权限。将 `scripts/dhry_pair.py` 复制到 PS。在同一次 PL 启动中退出其他控制台，使用 PYNQ 环境分别执行以下两组，每组按奇偶轮交替先后顺序。第一组使用镜像自带的 `/bin/dhrystone` 与 musl 全关内建函数版，第二组交叉切换两个选项。原始日志分别保留，逐程序核对摘要。

```sh
sudo env XILINX_XRT=/usr "$py" -B dhry_pair.py "$kit" pair1 /tmp/controls
sudo env XILINX_XRT=/usr "$py" -B dhry_pair.py "$kit" pair2 /tmp/controls --cross
```

把四份日志复制到工作站同一目录 `$logs`。用 `python3 -B scripts/dhry_results.py "$newdir" --capture "$logs" "$build" "$runtime/implementation.json"` 导出并检查全部记录。之后只需 `python3 -B scripts/dhry_results.py "$newdir"` 即可离线复算。

乘法微基准每个 hart 做 2,048,000 轮，每轮 256 条 MUL，八条独立依赖链。程序用 Python 大整数预先计算结果，并在所有 hart 结束后逐一核对。另用 11,556 对输入测试乘法高低半部及除法、取余，用 320 个操作数各测 32 种移位量和六种指令。浮点向量由 `scripts/fpboard.sh` 生成，含 SoftFloat 预期结果和五位异常标志。板上加载的是原生浮点操作码、输入数据及预期值，每个 hart 从不同的记录开始，走到表尾后绕回表头，把全部用例各执行一遍。每次都检查结果位、舍入模式和五位异常标志，覆盖不同核心同时使用不同精度和舍入模式的情况。架构仿真额外测试保留编码的拒绝行为。


`scripts/pipecheck.sh` 把同一段与地址无关的机器码送到 QEMU 和每个硬件核心。默认包含 64 个混合指令块，每块重复 16 次，使用连续读写同一寄存器、字节及半字存取、乘除法、分支和立即消费链接寄存器的跳转。每块额外构造两个不同基址寄存器指向同一字、部分字节改写后立即读取，以及两个相距一页的地址映射到同一 BRAM 行的情况。最终每核与 QEMU 比较 16 KiB 快照。可通过 `PIPE_SEED` 指定其他随机种子。

`scripts/alias.sh` 先检查 Sv32 页表映射、读写权限变化和重映射，再将一段机器码写入两页，通过 `fence.i` 同步指令。在虚拟地址 `0x9ffffff0` 和 `0xa0000000` 之间双向分支 1024 次，并核对寄存器值和返回地址。

`scripts/returns.sh` 先在关中断状态下让每核测量 256 个固定长度窗口。每个窗口跨过 260 条指令，另有 5 条循环指令。265 与 256 互质，因而覆盖 instret 低字节的每个起始值。窗口包含硬件乘除、访存、原子操作、栅栏和 CSR 读取。每个窗口的计数差都必须严格等于 260。

随后每核执行 256 轮随机深度的嵌套调用，范围是 1 到 64 层，覆盖常见叶函数和超出返回地址栈的情况。计时器中断会使用同一链接寄存器调用子程序。逐层核对返回位置、深度、累加值和栈指针，要求每核都实际处理过中断。

`scripts/recall.sh` 检查同组缓存行的回写。每个 hart 写两条相距 128 KiB 的行，随后偶数核、奇数核依次交叉读回，所有核心再检查自己的数据。64 轮中每轮更换数据，每行完整验证 16 个字。这个测试会同时触发本核脏行换出和远端脏行回收，并让多条地址竞争同一 L2 位置。

`N=26 bash scripts/probes.sh` 使用已编译的仿真器测试私有行。0 号核循环读取同组的三条缓存行，其余每核对各自的物理页完成 16,384 对读写并校验数据。`same` 使用相同页内偏移，`spread` 将起始地址分散到不同缓存组。0 号核用 `rdtime` 记录两次屏障之间的周期数，输出 `PROBE cycles`。L2 未命中计数包含启动和同步。用 `SIM=0` 可只生成裸机程序，两项程序均包含在板端 `run.sh test` 中。

完整构建还会运行 `sim/probe_tb.sv`。它在实际核心的探测端口上遍历 64 组、两路标记状态、物理页号匹配情况、读与独占探测、本地读与写，以及同组与异组访问。49,152 个组合分别检查重试、命中、失效与回写。

可在已编译仿真器后执行 `N=2 LATENCY=4 LATENCY_SPREAD=128 LATENCY_SEED=37 bash scripts/recall.sh`。此例对每次外部存储请求施加 4 到 131 周期的延迟，使用确定性伪随机序列。多核仿真会检查至少出现一次本地与远端两条脏行同时需要回写的情况。设置 `LATENCY_SPREAD=0` 使用固定延迟。

`scripts/fdrate.sh` 构建单独的浮点吞吐测试。每核执行 4096 轮，每轮 64 条 FMADD.S 和 64 条 FMADD.D，分成八条独立累加链。每核核对全部结果和异常标志。用 `python3 scripts/fdscore.py reports/board/<name>-verify.log` 检查所有核心的计时区间和实际指令总数。每条融合乘加按两次浮点运算计算，报告全机混合精度 MFLOPS。该结果受共享浮点单元和请求仲裁限制，独立于 Dhrystone 分数。

在 PL Linux 中执行 `fpbench` 运行同一段汇编。也可给出参与核心数和每核循环次数，例如 `fpbench 4 4096`。每个进程绑定一个 CPU，用编号选择初值和五种舍入模式之一，结束时检查八条运算链、FCSR 和 CPU 编号。日志逐核记录单调时钟起止值。`--stress` 包含这项测试。运行 `python3 scripts/fdscore.py --linux reports/board/<name>-h25.log` 可复算所有进程的整体用时、共同运行区间和总吞吐。
