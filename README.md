# MoreCore OS · 26 核 RISC-V 与 ARM 双 Linux 平台

<img src="assets/morecore-os.svg" width="108" alt="MoreCore OS">

在 AC880 Pro 的 XC7Z020 上，ARM 运行 PYNQ，PL 的 26 个物理 RV32IMAFD 核运行 MoreCore OS。两边独立调度进程。PS 管理位流、内存授权、SD 存储与网络出口。PL 可直接接受 SSH，也能在控制台关闭后继续运行。PYNQ Notebook 和 Python API 提供控制入口，计算与 I/O 路径由内核驱动、原生 C 服务和 RV32 工作线程完成。

**[1.1 安装与迁移](docs/QUICKSTART-1.1.md) · [平台指南](docs/PLATFORM.md) · [开发和移植](docs/PORTING.md) · [原生 GCC](examples/board-build/README.md) · [1.1 实板验收](docs/QUALIFICATION-1.1.md) · [1.0 实板验收](docs/QUALIFICATION-1.0.md)**

1.1.0 带 PS 服务启动时使用**持久化根文件系统**。OverlayFS 读取内存里的基础系统，把修改和删除记录写进 SD 上的 ext4。应用可以直接安装到 `/usr/local`，系统配置和用户文件跨重启保留。`/tmp`、`/run` 和 `/dev/shm` 保持内存速度。首次升级使用 `storage-plan` 查看 PS 空间，正常停机后用 `storage-migrate` 复制旧盘。**1.0 和 1.1 各用一块盘，后续改动分开保存。**

系统在挂载 SD 前从已同步的 [PS 取得时间](docs/CLOCK.md)，随后由 PL 自行计时。支持原版与定制 Linux 纯本地启动、按核地址翻译刷新和 [PL 原生矩阵库](docs/PORTING.md#pl-原生矩阵库)。在 PL 运行 `mcclock`、`mcgemm test` 和 `mcgemm 104 104 104 auto 1` 可检查时钟、矩形矩阵和自动选择线程数。配套的原生 C/C++ 开发包提供 PGO 和可选 MoreCore GCC 后端。

本地完整交付文件为 `release/MoreCore-OS-1.1.0-AC880-Pro.zip`，包含运行包、对应源码、两种原生开发包及源码、版本绑定的 PYNQ Notebook 和实测记录。解压后打开 `hp26yz2-1.1.html` 可查看磁盘对照、三轮编译和 20 次重启。发布目录不纳入 Git。历史 1.0 版可查看[性能与分段计时](docs/hp26yz2-1.0.html)，或用 `python3 -B scripts/replay_100.py` 复算公开表格。[1.0 验收标准](docs/RELEASE-1.0.md)与[历史候选数据](docs/QUALIFICATION.md)另列。

<details>
<summary>0.1.0 历史配置和性能</summary>

| 功能 | 0.1.0 参考配置 |
| --- | --- |
| 内核 | 默认高性能 Linux，另带未打补丁的 Linux 6.6.76。可在纯本地与加载独立驱动两种方式下启动 |
| 普通内存 | PL 本地 256 MiB，PS 默认补充 192 MiB，最高可补充 512 MiB。满配实测 Linux 识别 749.8 MiB。匿名页优先本地，顺序访问可提示使用扩展页 |
| 连续共享内存 | 默认 32 MiB 池，应用可动态申请 31 MiB。最大启动配置 64 MiB 池，可用 63 MiB |
| 文件系统 | `df` 显示根挂载。独立 ext4 镜像提供 `/persist` 和 `/root` 持久化。默认 SD，[eMMC 接线及迁移](docs/EMMC.md) |
| 网络 | 私有管理链路与独立的局域网 DHCP 地址。PL 提供 `morecore.local`、`morecore` 和密钥登录 |
| 矩阵乘法 | 416 阶 13 核 154.91 ms、26 核 119.68 ms。512 阶用时减少 28.5%。104 阶建议 13 核。见[口径与数据](docs/OS-RESULTS.md) |
| 整机吞吐 | 512 MiB 扩展、25 Hz、161.111 MHz，15 轮全核中位 **6305.3 DMIPS**，详见[逐核计时](docs/measurements/os-workers.csv) |
| 原生开发 | `libmorecore.a`、`/dev/mcshm`、整数变换、SAXPY 和可替换的矩阵计算示例 |

</details>

在已部署的板上，电脑使用已授权的 Ed25519 密钥连接 PL。首次连接前先在 ARM 的 `sudo bash platform.sh status` 输出中核对 PL 主机指纹。

```sh
ssh root@morecore.local
neofetch
rv32m
df -h / /tmp /dev/shm /persist
mcbuf status
```

在 ARM 上通过版本目录或对应版本的 PYNQ Notebook 管理系统。以下命令查看运行状态，并用 13 核和 26 核分别计算 416 阶方阵。ARM 会逐项校验两次计算结果。

```sh
cd ~/morecore/morecore-os-1_1_0-ac880-pro
sudo bash platform.sh status
sudo ./board/platform/mcmatrix 416 13 team
sudo ./board/platform/mcmatrix 416 26 team
```

满配时，先确认 PL 已停止、位流已加载，再在 ARM 上执行 `sudo bash platform.sh start 64 lan 512`。两个数字分别对应 64 MiB 独立连续池和 512 MiB 普通内存扩展。普通程序无需修改即可使用扩展内存。启动脚本为 ARM 留出至少 128 MiB 余量。

对应版本的实板记录和复核工具见发布附件。发布工具在 `release/` 生成运行包、对应离线源码包和 SHA-256。公开仓库不包含厂商 MIG、Vivado IP、板端数据和登录私钥。

**切换位流前先正常停止**。保存工作并退出 PL SSH 与计算客户端，再在 ARM 上当前运行版本的目录中运行 `sudo bash platform.sh stop`。必须确认 `/sys/module/mcps` 已消失，才可进入原版流程或切换其他 PYNQ Overlay。不要直接关停 ARM 或绕过驱动复位 PL。

<details>
<summary>原版独立 PL Linux 和 6300.9 DMIPS 基线（使用 current，不含 HP0 平台）</summary>

在 AC880 Pro 的 XC7Z020CLG484-2 上实现独立 RV32IMAFD 流水线。每个核心有自己的取指、整数执行、乘法器、寄存器、地址翻译和一级缓存。核心通过一致性协议共享 PL 侧 256 MiB DDR3 和同一个 Linux 内核。ARM 负责 PYNQ 下载、镜像搬运、串口和测试记录。

## 26 核实板结果

**Linux 全核 6300.9 DMIPS**。AC880 Pro 板上 26 个物理核全部在线，运行 Linux 6.6.76、Sv32 MMU 和 ilp32d 硬浮点用户程序。默认 25 Hz 调度节拍下，15 轮全核总分中位数为 6300.9，范围 6261.6–6314.2 DMIPS，每轮均超过 2000 DMIPS。相同系统单进程实测 251.1 DMIPS。

- CPU 时钟设为 166.67 MHz，ARM 对照 PL 周期计数实测 166.66 MHz。PL DDR3 为 256 MiB、x16、400 MHz，已逐字写入回读。
- 每个核心有独立的硬件整数乘法器。四组硬件除法器并行服务各自的核心。所有核心共用一个原生单、双精度浮点单元，每核分别保存浮点寄存器和状态。
- 布线后使用 41,551 个 LUT、44,919 个触发器、139.5 个 BRAM36 等效块和 180 个 DSP48E1。建立与保持裕量分别为 +0.002 ns 和 +0.039 ns。时序裕量小，重新综合或更换速度等级后应按新布线报告验收。

见[实测成绩与逐核时间戳](docs/RESULTS.md)和[缓存修正前后的并发对照](docs/SCALING.md)。在电脑上运行 `python3 scripts/evidence.py --accept 25` 可从记录逐轮重算，无需连接开发板。

从 [构建说明](docs/BUILD.md) 开始。公开仓库提供源代码、测试和依赖下载脚本。Vivado IP 和厂商提供的 DDR3 MIG 工程需在本地生成或导入。运行包、构建快照和日志由本地构建生成。以下操作适用于已在目标板部署的运行包。

对照 [STM32H743II 官方页面](https://www.st.com/en/microcontrollers-microprocessors/stm32h743ii.html) 给出的 480 MHz、1027 DMIPS。这里只比较多核总吞吐与 ST 的公开数值。工具链、存储体系与编译选项不同，不能据此推算单核性能或其他应用的速度。每轮每个进程运行 300 万次 Dhrystone 2.1，绑定不同 CPU，校验运算结果和起止时间。分数使用总迭代次数除以首个开始到最后结束的时间，再除以 1757。

## 连接已经在运行的系统

在 PYNQ Jupyter 的 `MoreCore/MoreCore.ipynb` 中可直接执行 `mc.run("uname -a")`、`mc.run("fpcheck")` 和 `mc.benchmark()`。也可将环境变量 `PYNQ_USER`、`PYNQ_HOST` 设为板卡用户名和主机名，从电脑终端进入 ARM，再连接 PL。

```sh
ssh "$PYNQ_USER@$PYNQ_HOST"
cd ~/morecore/current
sudo ./mcctl console
```

按回车显示 PL shell。执行 `uname -m` 应显示 `riscv32`。使用 **Ctrl + ]** 分离，PL Linux 继续运行。请按顺序使用 Notebook 和交互控制台，同时只有一个客户端能读取串口。

```sh
cat /sys/devices/system/cpu/online
head -8 /proc/cpuinfo
fpcheck
vmcheck
smpcheck 64 256
dhrystone "$(grep -c '^processor' /proc/cpuinfo)" 3000000
```

## 重新加载

仅适用于本项目核对过引脚和 PL DDR 的 AC880 Pro。重新加载会替换当前 PL 位流并丢弃 PL 内存。PS 仍运行 PYNQ。先保存 PL 中需要的文件，确认没有其他 PL 客户端在用。从 ARM 执行以下命令将加载位流，逐页校验镜像并启动 Linux。

```sh
cd ~/morecore/current
bash run.sh verify
sudo bash run.sh boot
```

若从零安装，先将所需运行包复制到 ARM，解压到 `~/morecore/`，进入解压后的子目录即可使用同样的 `run.sh`。在 `~/morecore/` 下建立指向该子目录的 `current` 符号链接，并把源码包的 `notebook/` 内容放入 `~/jupyter_notebooks/MoreCore/`。PYNQ Python 默认在 `/usr/local/share/pynq-venv/bin/python`。可用环境变量 `MC_PYNQ_PYTHON` 指向其他已装 PYNQ 的环境。

需要关闭客体时，**只在确认是 riscv32 的 PL 控制台**执行 `poweroff -f`。控制台自动退出后，在 ARM 上执行 `sudo ./mcctl stop` 释放 PL DDR，再用 `sudo bash run.sh start` 启动。不要在 ARM 主机的 shell 中执行关机命令。默认节拍 25 Hz 有利于多核吞吐，若应用要求更细的调度节拍，可在 start 或 boot 后显式指定 100。

## 复测与开发

在 ARM 终端从运行包目录执行下列命令，可直接复测已经启动的 PL Linux。先分离其他控制台。默认跑 15 轮，逐轮核对各进程时间戳，汇总全核总分的最低值、中位数、最高值和达到 2000 DMIPS 的轮数。中位数达到目标时返回 0。仅需快速查看一轮可加 `--repeat 1`。

```sh
cd ~/morecore/current
sudo env XILINX_XRT=/usr /usr/local/share/pynq-venv/bin/python -u retest.py
```

- [编译、验证和打包](docs/BUILD.md) 包括 WSL、Vivado、裸机、原生浮点、Linux 压力和计分方法。
- [CPU 与系统结构](docs/DESIGN.md) 说明关键实现、地址空间和当前限制。
- [验收记录](docs/RESULTS.md) 列出板上测得的时钟、资源和性能。
- Linux 6.6.76 配合 musl 和 BusyBox，根文件系统在内存中。PL 目前仅验证回环网络和内存盘，可通过 ARM 控制台交换文件。PYNQ 的以太网、SSH 和 Jupyter 由 ARM 运行。系统没有自动写入 SD 卡启动区。


</details>

## 许可

原创 RTL、软件、验证程序和文档采用 [Apache-2.0](LICENSE)。第三方代码与 Linux 补丁适用各自的许可，详见 [NOTICE](NOTICE)。
