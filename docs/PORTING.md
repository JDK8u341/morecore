# MoreCore OS 构建与移植

已验证的板型为 AC880 Pro。以下内容面向负责硬件、内核或计算库的开发者。首次使用已构建的包见[板端指南](PLATFORM.md)。[原版构建说明](BUILD.md)记录了基础工具链和不含 HP0 的版本。

## 从源码复建

建议使用大小写敏感的 Linux 文件系统、无空格的路径和全新的 `MC_BUILD`。实测环境为 WSL 2 Ubuntu 22.04、Python 3.10、Xuantie-900 Linux V3.0.2 GCC 14.1.1、支持 `rv32imfd/ilp32d` 的裸机多库 GCC、Icarus Verilog 和 Windows Vivado 2026.1。除[基础依赖](BUILD.md)外，系统仿真需要 `qemu-system-riscv32`、iproute2、带 `udhcpd` 的 BusyBox、e2fsprogs、OpenSSH 客户端、`unshare -Urn`、TUN 和 macvlan。确保 `ip` 在 PATH 内。内核和 RV32 程序均可在没有板卡的机器上编译。

**核对一对已发布的 ZIP**。先从可信副本核对两个 ZIP 的 SHA-256，再将两个包解压到同一目录下。进入源码目录，使用全新的输出目录。脚本从配套记录读取板型、核数、时钟和自定义算子，在隔离网络的命名空间里构建软件，核对所有随包软件文件、硬件报告和位流摘要。加上 `--qemu` 可验证启动和时钟故障处理。历史测量文件对应 0.1.0，单独用 `platform_measurements.py` 验证。

```bash
python3 -B scripts/platform_measurements.py
JOBS=4 python3 -B scripts/platform_replay.py ../morecore-os-1_1_0-ac880-pro \
    --rebuild "$HOME/mc-check-01" --qemu
```

**手工复建**。在解压出的 `src-…` 根目录执行。此包的 `BUILD.txt` 记录了该版时钟。Git 检出的旧版 `BUILD.txt` 不能用于推断新位流时钟。

```bash
sha256sum --quiet -c SHA256SUMS
export MC_BOARD=$(sed -n 's/^MC_BOARD=//p' BUILD.txt)
export N=$(sed -n 's/^N=//p' BUILD.txt)
export CORE_HZ=$(sed -n 's/^CORE_HZ=//p' BUILD.txt)
export MC_BUILD="$HOME/morecore-os-build"
export MC_IMAGES="$PWD/build/platform/images"
export MC_MIRROR="$PWD/sources"
export MC_TICK_SKEW=$(sed -n 's/^MC_TICK_SKEW=//p' BUILD.txt)
export MC_KERNEL=$(sed -n 's/^MC_KERNEL=//p' BUILD.txt)
export JOBS=4
python3 -B scripts/board_profile.py
bash scripts/platform_build.sh
bash scripts/platform_qemu.sh
```

`sources/` 包括通过 SHA-256 校验的 Linux 6.6.76、musl 1.2.5、BusyBox 1.36.1、riscv-tests、SoftFloat、[Dropbear 2026.95](https://matt.ucc.asn.au/dropbear/releases/) 和 [OpenSBI 1.6](https://github.com/riscv-software-src/opensbi/releases/tag/v1.6) 源码。缺少镜像时构建脚本按固定地址下载并校验。工具链、板厂 MIG 工程、Vivado IP 和用户数据均需另备。后续开发可用 `bash scripts/platform_build.sh incremental` 复用工具链与源码目录。改编译器、ABI 或跨版本升级时使用空构建目录。

构建脚本将平台内核放入独立的 `linux-platform` 目录。`sw/uniform-harts.patch` 仅对同构 MoreCore 设备树复用首核的非对齐访问校准。`sw/tiered-memory.patch` 通过 `mc_local_first` 选择匿名页分配策略。`sw/platform_defconfig` 与基础配置合成 25 Hz 和 100 Hz 两套配置。`sw/mc_platform.c` 内建到内核。两个定制镜像共用静态 musl 用户空间，调度节拍和 `nohz_full` 的设置随镜像和设备树一起切换。

`scripts/upstream.sh` 重新校验原始归档，在空目录解压并构建未打补丁的 Linux 6.6.76，使用标准 100 Hz 和 `NO_HZ_IDLE`。同一份 Image 支持两种启动方式。`start-local` 使用本地内存、SBI 控制台和独立的 PL I²C 适配器模块，不加载 HP0 模块或 PS 服务。`MC_LINUX=upstream` 配合 `start` 还会加载由同一源码树构建的 `mc_platform.ko`，提供 HP0 和外设，随后关闭进一步的模块加载。两种原生模式均保留标准内存分配策略和 M 整数乘除指令。

定制独立模式 `start-local morecore` 使用 25 Hz 内核和本地 initramfs。`sw/sv32-tlb.patch` 在 SBI 能力查询成功后启用首次安装空 PTE 的优化，COW 替换和权限改变沿用正常刷新。启动参数 `mc_mmu=off` 可单独关闭这部分优化。处理器通过硬件处理 RISC-V SBI、跨核刷新和页表遍历，不向 ARM 转发缺页。

在 `profiles/` 里为带 RTC 的板型成对提供 `.i2c.xdc` 和 `.i2c.dtsi`。修改引脚前确认电平、上拉、地址和共享总线的所有设备。硬件构建会记录实际 I²C 引脚，打包时与板型逐字节核对。见[时钟接口和离线测试](CLOCK.md)。

QEMU 在独立网络命名空间内启动四个 RV32 核，使用临时密钥和临时 ext4 文件，依次引导两个定制内核及原生内核的独立、联网两种配置。独立配置只验证本地功能。联网配置使用 832 MiB 的物理地址范围，其中普通 RAM 为 256 + 512 MiB，两段之间隔开完整的 64 MiB 窗口。定制和标准内核分别校验 624 和 544 MiB 普通进程内存。OpenSBI 测试补丁只在宿主内存一致的模型上把缓存同步转为屏障。QEMU 验证软件协议和 SSH、DHCP、名称解析、持久化、异常退出与计算结果。测试还会在隔离网络内模拟 mDNS 重名、查询压缩与已知记录抑制，并在进程占用挂载时检查拒绝停机后能否恢复 `/root`、SSH 和计算。真实脏行探测、HP0 写应答、门铃中断、跨时钟域和频率仍需 RTL 与实板验证。

## 增加板型

复制 `profiles/ac880-pro.conf` 并设置独立的 `BOARD_ID`，例如 `lab-zynq`。在 Windows 和 WSL 中分别设置 `MC_BOARD`。`scripts/board_profile.py`、`board/profile.tcl` 和运行包中的 `board.conf` 共享这组值。配置文件仅接受简单的 `KEY=VALUE`。容量用不带前导零的十进制，MIG、XDC 使用仓库内的相对路径，PYNQ 解释器为 ARM 上的绝对路径。执行 `python3 -B sim/board_profiles.py` 可用 Tcl 8.6 交叉核对 Linux 和 Vivado 解析器。该检查包含独立的板型、迁址、容量边界和错误配置。

| 字段 | 要核对的实物或配置 |
| --- | --- |
| `BOARD_ID`、`BOARD_MODEL`、`DT_COMPAT` | 文件名、显示名称、设备树兼容串。第二兼容串 `morecore,hp0-system-v2` 仅适用于相同的执行和缓存语义 |
| `PART`、`CLOCK_HZ`、`LOCAL_MIB` | 本版限定 XC7Z020CLG484-2、50 MHz、PL 本地 256 MiB。器件、速度等级、时钟或容量变化时须先修改 RTL、地址译码、内核分区与时序检查 |
| `XDC`、`MIG` | 对照原理图核查引脚、电平、时钟、DDR 宽度和时序。提供本板自己的文件，路径相对仓库 |
| `GP0_BASE` | PS 主端口访问的 8 KiB 对齐窗口，必须同时匹配硬件译码、PS 地址图、`mcctl` 和 `mcps`，避免与其他设备重叠 |
| `RAM_MIB`、`POOL_MIB`、`DISK_MIB` | 默认扩展页总量、连续池和首次创建的 SD 镜像大小。设备树的可选容量集合见 `scripts/board_profile.py` |
| `PS_NIC`、`PYNQ_PYTHON` | ARM 上的实际有线网卡与安装 PYNQ 的解释器。换账号还需修改 Notebook 中的安装路径 |

ARM 侧本版验证于 PYNQ 2.7、Linux 5.4.0-xilinx-v2020.2、Cortex-A9 硬浮点和 1 GiB DDR。换 ARM 内核时核查 DMA API、VMA 标志、Kbuild、TAP 与包套接字接口。连续池需要 CMA。普通扩展使用独占的 4 KiB 页及 PS 内核维护的页表，DMA 地址须在低 1 GiB 内。HP0 为 64 位，PS 与 PL 都采用小端。若使用其他 SoC、IOMMU 或硬件一致性端口，先重新设计映射和所有权交接并验证总线地址边界。

## FPGA 与交付物

1.1.0 沿用 1.0.0 的 `hp26yz2` 位流和 `standard` 配置，使用标准 RV32M 乘法。历史版 `hp26n` 是另一个位流。源码 ZIP 中 `hardware-snapshot/rtl` 和 `hardware-snapshot/board` 保存该次实现的输入。即使源码中包含可选的双路点积指令，也不能据此假定固件启用了它。复建参考版硬件时，在新的工作目录内使用快照的 `rtl/` 与 `board/`，同时保留顶层的 `profiles/`、`scripts/` 与其他软件文件。软件复建与核对直接在原始解压目录执行。新生成的位流须按本节重新验收。

AC880 Pro 的 MIG 由 `python3 scripts/import_mig.py /path/to/mig_b.prj` 导入并校验。其他板需自行核查板厂工程并提供板型专用路径。`board/ip.tcl` 将已知格式的 AXI 用户接口改为原生接口并调整 bank machine 数量，若 XML 格式不同应重新审查。先在 Windows 项目根目录生成对应板型的 IP，再启动一次独立命名的布局布线。

```powershell
$env:MC_BOARD = "ac880-pro"
vivado -mode batch -source board/ip.tcl -tclargs platform-irq
vivado -mode batch -source board/build.tcl -tclargs 26 os26 ExtraNetDelay_high platform-irq normal standard
```

此处 `platform-irq` 将 `IRQ_F2P[0]` 连至 PS，使用 `build/vivado_irq_<板型>`。没有空闲中断线时可将**两条命令**的 `platform-irq` 同时换为 `platform`，对应 `build/vivado_hp_<板型>` 并使用轮询。缓存与板型配置、MIG 原文件绑定。变更后须重新运行 `board/ip.tcl`。可选第五个参数 `170` 调整布局布线目标。最终选择的频率始终由实际放置的 PLL 与布线时序决定。每次硬件试验请使用新名称，保留原测试的独立报告。也可在保留了综合检查点的同一源码树中运行以下命令。`platform-170` 只支持从 `synth` 恢复，继承原有的硬件中断布线配置。

```powershell
vivado -mode batch -source board/resume.tcl -tclargs os26 synth os26b platform-170
```

回到 WSL 项目根目录。核数和时钟必须来自本次位流。下面的示例假设 `os26` 为 26 核、`MC_BUILD` 和 `MC_IMAGES` 已按上文设置。若首次构建，先运行完整的 `platform_build.sh`。不要把旧位流的内核配置、DTB 或缓存协议拼进新包。

```bash
set -e
export MC_BOARD=ac880-pro N=26
run=os26
name=morecore-os-1_1_0-ac880-pro
python3 -B scripts/implementation.py "reports/$run"
export CORE_HZ=$(awk '{print $4}' "reports/$run/pll.txt")
bash scripts/platform_build.sh
bash scripts/platform_qemu.sh
python3 -B scripts/platform_package.py "$run" --name "$name"
python3 -B scripts/platform_source.py "$name"
(cd release && sha256sum -c "$name.sha256")
```

运行包含位流、两套定制内核和一份未打补丁的原生内核、三种 initramfs、254 个设备树（3 组各 84 种容量组合及 2 个独立配置）、PYNQ Notebook、原生库和驱动源码、标志图及许可说明。`platform_source.py` 核对运行包、源码清单和布线记录，另生成含依赖归档的源码包以及两个 ZIP 的校验文件。可用 `python3 -B scripts/platform_inventory.py verify` 比对构建输入和输出。封包脚本会拒绝修改过的 PL 源码和过期镜像组合。运行包与配套源码包一起分发。不得将 PS 数据镜像、用户密钥、开发机工具链、生成的 Vivado IP 或板厂 DDR 工程混入公开包。原始实现输入位于源码包的 `hardware-snapshot/`，不含需自行导入的厂商工程。后续源码与该次实现输入的差异可用 `diff -ru hardware-snapshot/rtl rtl` 查看。

## PL 原生矩阵库

在 PL 的本地编译环境中包含 `sw/mc_gemm.h`，将 `sw/mc_gemm.c` 与应用一起用 `gcc -O3 -fomit-frame-pointer -pthread -static` 编译，保留同目录的 `mc_panel.h`。内置的 `mcgemm` 可执行文件提供了可运行示例。只需要 Linux 线程、futex 和普通内存。

从 rc2 开始，最多 4 个线程重打包输入，乘法仍使用显式请求的团队。若最后一批任务不足且行数整除 32，则可以把 32 行分成两个 16 行任务。辅助线程只在被允许的 CPU 集合内尝试绑定，保留调用者的亲和性。线程不足以同时调度时，等待者直接使用 futex。可以同时运行时先有限自旋，再休眠。4 KiB 页上为辅助线程分配一段连续的虚拟地址，每个栈前保留不可访问的保护页。

内置的静态 `mcgemm` 额外链接了专用的 musl 1.2.5 线程对象。在已完成系统构建的源码树里，`bash scripts/gemm_thread.sh "$MC_BUILD/mcgemm-thread.o"` 从原文件和 `sw/musl-gemm-thread.patch` 重建它，使用与该次构建相同的内部头文件和编译选项。该对象只在当前程序的线程列表锁进入睡眠前做有限次轮询。系统 libc 和其他程序保持原样。应用可以直接使用标准 pthread 库。不要混用不同 libc 版本的内部对象。

传 `auto` 或在 C 中先调用 `mc_gemm_suggest_workers(m,k,n,calls)`，可估算一次计划内完成 `calls` 次乘法的线程数。估算考虑打包开销、建立和回收线程、余下的块数和可用核数，常数来自 AC880 Pro 的实板采样。维度或调用次数无效时返回 0。迁移板型时请对照固定线程数重新测量。显式线程数的语义不变。实板上运行 `sh pl-auto.sh mcgemm`，工作站上使用 `python3 -B scripts/pl_auto_results.py auto.log "$binary"` 核对计时、执行文件和输出数。

宿主机和 RV32 可分别构建 `sim/gemm_plans.c`。它覆盖同时使用两个独立计划、非页对齐数据、输出边界、单线程、超额订阅、输入变化和部分初始化失败。以下命令使用链接器模拟创建第 1 至第 7 个辅助线程失败，检查错误返回与资源回收。也可在允许的 CPU 列表中选择一个或两个不相邻的核，用 `taskset` 运行同一个测试。

```sh
gcc -O2 -Wall -Wextra -Werror -pthread -Isw -DMC_TEST_CREATE_FAILURE \
    -Wl,--wrap=pthread_create sim/gemm_plans.c sw/mc_gemm.c -o /tmp/gemm-plans
timeout 90 /tmp/gemm-plans
```

完成 PL 系统软件构建后，在同一 `MC_BUILD` 环境运行 `bash scripts/gemm_checks.sh`。脚本使用地址和未定义行为检测器、受限 CPU 集合、QEMU RV32 和两种大方阵对照。实板上使用 `sh pl-matrix.sh mcgemm 4` 进行复用测试。再用 `sh pl-matrix.sh mcgemm 1` 为每个样本只调用一次乘法并直接销毁计划。分别以 `python3 -B scripts/pl_matrix_results.py reuse.log` 和 `python3 -B scripts/pl_matrix_results.py --once once.log` 检查，避免多次调用后的线程状态掩盖一次性工作的线程回收时间。

两份日志来自同一次启动时运行 `python3 -B scripts/pl_matrix_results.py once.log --paired reuse.log "$binary" --accept --csv new.csv`。它核对同一启动、时钟、执行文件、调度参数、允许的 CPU 集合及全部矩阵记录。两种模式的 416 和 512 阶都要满足 26 核完整首次用时低于 13 核，才会导出计时表。

```c
struct mc_gemm *plan;
int rc = mc_gemm_create(&plan, m, k, n, workers);
if (!rc) {
    rc = mc_gemm_run(plan, a, b, c);
    mc_gemm_destroy(plan);
}
```

A 为 M×K，B 为 K×N，均为行优先的有符号 16 位整数。C 为 M×N 的无符号 32 位整数，每个积和按 2³² 取模。维度为 1–2048，工作线程数为 1–32，包含调用者。三块数组不得重叠。独立计划可并行使用，一个计划同一时刻只能由一个调用方运行或销毁。复用计划可分摊线程和工作区成本，空闲线程在 futex 上等待。每次调用都重新打包输入。4×4 乘加内核只依赖 RV32M，一次处理 16 个 K 元素，尾部行列填零，最终写回仅覆盖真实结果。

## 两个 Linux 之间的接口

PS 的 GP0 负责配置和启动，PL 的 HP0 负责数据。通用页表和共享池地址由 PS 内核驱动独占管理。页表使用小端物理页地址和有效位，硬件缓存 64 个转换项。共享池直接按基址加偏移访问。将 PL 停机、排空事务并撤销映射之后，PS 才可释放页。正常工作时不要绕过 `platform.sh` 改寄存器。

| GP0 相对偏移 | 用途 |
| --- | --- |
| `0x40` | 平台硬件标识 `0x4d434832`（MCH2） |
| `0x44`、`0x48`、`0x4c` | 共享区 PS 总线基址、MiB 数和 HP0 活动状态 |
| `0x50`、`0x54` | 普通扩展的页表总线基址与 MiB 数 |
| `0x58` | 从 PS 通知 PL 的 hart 0，触发 S 级外部中断 |
| `0x5c` | 能力标记。位 0 表示 PS 可通知 PL，位 1 表示 PL 可向 PS 发送硬件中断，位 2 表示普通扩展上限 512 MiB |
| `0x60` | 支持反向中断时，写 1 确认并使能，写 0 屏蔽并清除。读位 0 为使能状态，位 1 为待处理状态 |

### 内存授权与中断

PL 物理地址从 `0x80000000` 起按 30 位偏移解码。`0x90000000` 起的前 192 MiB 扩展映射到转换表项 0–49151，`0xa0000000` 起的后 320 MiB 接续到表项 49152–131071。`0x9c000000` 起的 64 MiB 整段留给共享区，即使实际共享池较小也不能将空余段交给 Linux。大容量配置的设备树 `memory/reg` 使用两组起始地址和长度。FPGA 先核对完整的 MiB 序号和授权长度，随后才缩窄成表内偏移。PS 驱动拒绝向不具备能力位 2 的位流申请超过 192 MiB。

PL 只在磁盘请求、计算请求、网络发送、工作完成和网络上线五个序号行的 HP0 写响应成功后才拉高中断。普通内存和应用缓冲区写入不会触发。多个事件可以合并，驱动应按共享序号排空队列。确认与新完成同周期时保留新事件。

启用中断时，ARM 的 I/O 主线程可直接完成一个不超过 4 KiB 的求和或按位反转请求，前提是专用线程已让出队列。原子操作保证同一时刻只有一个消费者。磁盘 I/O、清零和大块计算始终交由各自的工作线程。`sim/platform_host.c` 交替提交大小不同的请求，覆盖序号回绕、重复通知和回退到轮询。

本板将 [IRQ_F2P 的第 0 位](https://docs.amd.com/r/en-US/ug585-zynq-7000-SoC-TRM/Interrupt-Signals) 接至 GIC 61。PYNQ 设备树使用 `<0 29 4>`，表示 SPI 29、高电平触发。启动脚本按名称 `fabric`、设备树中断及 `uio_pdrv_genirq` 驱动选择空闲的 [UIO](https://docs.kernel.org/driver-api/uio-howto.html) 设备，不依赖固定的 `/dev/uioN` 编号。ARM 服务收到通知后确认硬件并重新启用 UIO，中断模式下每 20 ms 还会复查队列。缺少匹配设备、设备已被占用或启动时设置 `MC_PS_IRQ=off` 时使用轮询。移植时要重新核对中断线，避免覆盖其他 PYNQ 外设。

共享控制结构在 `sw/mc_platform.h`。本版标识为 `MCP5`。发送帧和接收帧的头部都占 18 字节，含长度、端口、填充和 10 字节 `virtio_net_hdr`，让未打标签的 IPv4 首部按 4 字节对齐。TX 和 RX 环各有 32 个槽，每槽分别为 4 KiB 和 16 KiB。大帧可占相邻多槽。跨环尾的部分使用预留的连续空间，计数器按整帧所占槽数递增。PS 和 PL 都要验证长度、剩余的槽数和分段信息。保持固定大小的整数、独立的描述符和序号缓存行，禁止传递任一侧的虚拟指针。SBI 同步调用 `0x09004d43`、函数号 0，寄存器 a0 为 64 字节对齐的 PL 共享区物理地址，a1 为缓存行数减一，一次不跨页。修改 ABI 时同时更新两端、标识值、仿真和打包校验。

### 可选硬件能力

SBI 扩展 `0x09004d43` 的功能号 1 接受单个 4 KiB 物理页。只允许普通内存，拒绝低端启动保留区、共享池、非对齐地址和越界地址。功能号 2 仅查询，成功时返回页大小 4096。低地址与高地址的扩展区还要受到 HP0 页表授权限制。功能号 3 只读。调用成功且返回值的最低位为 1 时，全部核支持 `Xmorecore` 的有符号双路点积。旧硬件未提供此接口时，Linux 继续走普通软件路径。

清页时逐个处理 64 字节缓存行。先收回其他核的写权限并撤销对应的 LR/SC 保留，再在 L2 覆盖整个缓存行，可以跳过旧内容的 DDR 读取。替换时仍须等待不同地址的脏行完成写回。定制内核在启动时先用非零页自检，成功后只在需要首次清零的匿名页上启用。关闭加速或调用失败时回到 Linux 的 `clear_user_highpage`。原生内核加载的外部模块不更改页分配器。

`Xmorecore` 使用 RISC-V CUSTOM-0 编码 `.insn r 0x0b,0,0,rd,rs1,rs2`。分别将两个寄存器的低、高半字视为有符号 16 位整数，低乘低、高乘高，再将和的低 32 位写入 rd。运算复用每核的乘法器，不增加上下文寄存器。只有平台构建启用这个编码。SBI 查询、工作线程启动自检和 OPEN 能力协商都成功后，ARM 库才会使用成对输入。`morecore_matrix_dot16(ctx)` 返回本会话的选择。`rv32m` 会在声明支持的每颗 CPU 上额外检查点积，原有的八条 M 指令仍逐一执行。

## 编写计算内核

`board/platform/mcmatrix.c` 在 ARM 上分配共享区、打包矩阵并校验输出，`sw/mc_matmul.c` 在 PL 工作线程中计算。示例算子 256 接收两个有符号 16 位方阵，输出每个累加和的低 32 位。先检查阶数 n 是 4 的倍数、在 4–1024 之间，再用 `mc_matrix_bytes(n)` 计算长度。两端使用同一版 `sw/mc_platform.h`。

- n ≤ 160 时，缓冲区为 `8*n*n` 字节，依次放 A、B 和 4×4 输出块。行方向先分成最多 4 个带，再将每个带的列切给不同工作线程。每个 4×4 块从寄存器清零开始，沿 K 方向累加完才写回一次。对于能在 128 KiB L2 内同时容纳多组输入和输出的小任务，按整组连续工作核拆分批次，组内采用相同的矩形划分。
- n > 160 时，令 `w = (n+31)/32`，为每个 32×32 结果块分配两页，共 `8192*w*w` 字节。边缘仅计算真实的行、列和 K 项。每页前 1 KiB 为 A 面板，中间 2 KiB 为半块结果，末尾 1 KiB 为 B 面板。`mc_matrix_output(n,i,j)` 返回从缓冲区起点算起的 32 位字偏移，其中 i 和 j 都是 4 的倍数。
- 8 KiB 两路 L1 数据缓存中，同一结果块的两半占相同的 32 组、各一路。输入占另外 32 组。对第 z 个 K 面板，输入行块或列块 b 放在第 `z*w + (b+z)%w` 页，避开固定跨距对二级缓存的集中访问。
- PL 按每四行块一组，组内按列分配，末轮按余量计算参与者数。每轮至少有 8 个参与者时，在清零结果后同步，防止各核使用同一输入面板的时刻相隔过远。超过 16 个参与者时每 256 项 K 再同步一次，否则每 512 项一次。每个线程独占结果缓存行，边缘块保持相同的同步次数。示例的同步计数器由串行分发的单个任务独占。

批量入口 `morecore_matmul_batch(ctx,harts,n,count,a,b,out,&time)` 接受三组连续、行优先的数组，每组含 `count*n*n` 个元素。先用 `morecore_matrix_batch_bytes(n,count)` 求映射长度。返回 0 表示阶数或数量无效，或总长度超过最大共享容量。实际打开时还要满足本次启动的共享池大小。在普通 RV32M 上，`count=1` 沿用算子 256，算子 257 的 `rounds` 表示 2–4096 个独立矩阵对。支持点积时使用算子 258，数量范围为 1–4096。它把相邻的两个 K 值按低半字在前的顺序配对，每 4 个寄存器放同一对 K 值对应的四行或四列。输出格式相同。第 j 个矩阵对的起点是 `j*mc_matrix_bytes(n)`，按字节计算。

将大矩阵的一批输出块顺次编号，一轮可跨两个矩阵。只有整批的最后一轮可以少于指定核数，否则先完成的线程可能误入下一组的屏障。主机测试用不同线程的独立副本和带标记的输出区检查重复写、漏写和输入破坏。`sim/arm_matrix.c` 对所有合法阶数检查 ARM 打包和输出还原。

在优化编译的 RV32M 上，4×4 内核将 16 个累加值保留在整数寄存器中，交错安排独立乘法和加法以覆盖两拍数据依赖。使用其他流水线或工具链时可以定义 `MC_PORTABLE_MATRIX` 使用纯 C 实现。`sim/matrix_host.c` 覆盖边界尺寸及每个输出仅由一个线程写入的约束。QEMU 和实板另用带符号的随机矩阵对照 ARM 计算结果。

在发布包的 ARM 根目录可复测下列工作负载。中间两项对比 13 核和 26 核在相同矩阵上的表现。`compute_ms` 包含线程调度，`release_ms` 为归还缓存所有权，`dispatch_ms` 是提交到返回，`with_pack_ms` 再含 ARM 输入打包。第二次提交交换 A 的上下半部，检查行置换后的结果。加上 `team` 或 `sleep` 参数可查看两次还原结果的合计 `unpack_ms`，以及包含一次打开、两次打包、执行和还原、一次关闭的 `total_ms`。它不含 ARM 的参考计算和输出检查。`matrixbench.py` 交替正反顺序执行两种策略与 13、26 核组合，检查每个样本再计算中位数。

```sh
sudo ./board/platform/mcverify 26
sudo ./board/platform/mcmatrix 416 13
sudo ./board/platform/mcmatrix 416 26
sudo ./board/platform/mccompute 4 26 512
```

在 PS 上重复测量时请使用运行包中的 PYNQ 解释器。测试会占用原生计算通道。每个会话交换左矩阵的上下半部后再提交一次，两次都由 ARM 逐项验证。每一轮都会反转上一轮的测试顺序，避免固定的先后顺序偏向某一组。

```sh
source ./board.conf
sudo env XILINX_XRT=/usr "$PYNQ_PYTHON" -B matrixbench.py --measure > /tmp/teams.csv
sudo env XILINX_XRT=/usr "$PYNQ_PYTHON" -B matrixbench.py --measure --batch > /tmp/batches.csv
sudo env XILINX_XRT=/usr "$PYNQ_PYTHON" -B matrixbench.py --measure --burst > /tmp/burst.csv
python3 -B matrixbench.py /tmp/teams.csv
```

`--burst` 每组先空闲 80 ms，然后接连打开和关闭八次会话。分开报告第一个和其余七个，统计时不把预留的空闲时间计入任务耗时。位流和工作线程均支持点积时，可用 `--compare` 在相同硬件上交替运行 `mcmatrix-rv32m` 和 `mcmatrix`。两个客户端使用同一套源码，前者在编译时禁用配对输入。没有点积能力时该对照会直接报错。

在构建机上执行 `N=26 bash scripts/platform_rtl.sh`，再运行 `N=26 bash scripts/platform_matrix.sh 208 13 26`，可在 RTL 模型上比较同一内核的计算周期。使用支持点积的模型时，在第二条命令前加 `MC_DOT16=1` 来测试算子 258。可设 `LATENCY`、`LATENCY_SPREAD`、`LATENCY_SEED` 调整 DDR 响应，或为更大矩阵增加 `CYCLES` 上限。模拟器直接装入输入及独立参考结果，计入工作核起跑、计算和汇合。没有 Linux、ARM 调度和真实 DDR，不能将这里的周期直接当作板上用时。

`board/platform/mcgro.h` 在 PS 上只合并已收到的相邻局域网帧。只处理不分片且设 DF 的 IPv4 TCP 数据，TCP 头为标准头或仅附相同的时间戳选项。每个原始报文分别校验 IP 和 TCP 校验和，并检查地址、端口、确认号、窗口、序号连续性、选项和标志位。PSH 和短段结束当前组合，生成的分段帧不跨 16 KiB 槽。不符合条件时逐帧交给 PL，不为等候下一段额外延迟传输。`sim/platform_host.c` 在本机成对套接字上覆盖回绕、坏校验和、不连续序号及不同端口等边界。

自定义时将 C 文件放到 `sw/` 下，设置 `MC_KERNEL=sw/my_kernel.c` 再构建。它替换示例矩阵入口，保留整数变换和浮点 SAXPY。示例客户端仅适用于默认算子。实现以下函数，包含 `mc_platform.h`。每个参与核接到一次调用，`id` 为 0 到 `t->harts-1`。返回 0 表示成功，出错返回正的 errno。应检查操作号、长度、参数和溢出，未知操作返回 `EOPNOTSUPP`。计算过程不可修改描述符，不能越过 `t->bytes`，结束后不能继续持有缓冲区。

```c
int mc_kernel(const struct mc_task *t, void *data, unsigned id)
{
    if (t->op != MC_TASK_CUSTOM + 3) return EOPNOTSUPP;
    if (t->rounds != 1 || (t->bytes & 3)) return EINVAL;
    uint32_t *words = data;
    unsigned lines = (t->bytes + 63) / 64;
    unsigned first = 16 * (lines * id / t->harts);
    unsigned last = 16 * (lines * (id + 1) / t->harts);
    if (last > t->bytes / 4) last = t->bytes / 4;
    for (unsigned i = first; i < last; ++i) words[i] ^= t->multiplier;
    return 0;
}
```

示例还需包含 `<errno.h>` 和 `<stdint.h>`。ARM 通过 `morecore_custom(ctx, 259, harts, 1, mask, 0, &time)` 调用，`mask` 传入 `multiplier`，第二个参数槽为 `addend`。代码在构建时静态链接，运行时只允许整数操作号。单核任务由 CPU 0 上的调度线程完成，多核任务通过 futex 位掩码只唤醒参与计算的线程。各核在没有工作时阻塞等待。不得让 PL 用户程序与 PS 同时修改同一数据区。

## 检查缓存和执行流水线

开发树中，宽物理地址配置的 DTLB 在 M 级同时比较两个物理页候选，T 级再选择命中的一路。权限检查、失效冲突检查和写入提交仍在原有位置。只读预查不会改变标签、LRU 或 DDR。若任一核交还脏行，必须丢弃预查并完成回写。原地升级跳过 L2 访问时也要撤销预查。相邻的两个缺失请求只有在仲裁结果仍与预读的请求一致时才可直接交接。

`sim/l2_tb.sv` 独立保存最新数据，并覆盖早期命中、改写、重定向和清除。`scripts/platform_rtl.sh` 还会检查同时出现两条脏行、预取的请求是否仍归属同一核、清页是否覆盖所有字。`scripts/logic_test.sh` 可通过 `VIVADO_VERILOG` 指定本机的仿真库，交叉验证行为模型和 DSP48E1 模型。交付位流的功能以源码包 `hardware-snapshot/` 与该板运行时查询为准。

## 新板验收

1. 检查布局布线后报告。要求无未布通网络，建立、保持和脉宽检查通过，MIG 时钟独立，内部端点完整约束，跨时钟域和总线偏斜检查通过。逐项复核外部输出端约束。`scripts/implementation.py` 的通过结果只覆盖脚本中的检查项。
2. 执行 `scripts/hp0_test.sh` 和隔离的系统仿真。前者覆盖 GP0 迁址、29 与 30 位偏移的 Sv32、SBI、多核探测和带背压的 HP0 读写。`sim/hp0_guard_tb.sv` 测试 15 种普通授权 × 9 种共享池，按 MiB 检查整个地址范围的首末缓存行与读写方向，共 552,960 个组合。调整地址布局时同时修改 `board/hp0.sv`、`board/bridge.sv`、RTL 缓存与 TLB、引导代码、设备树、驱动和测试。
3. 在可替换 PL 的空闲板上依次执行 `setup`、`load`、`check`、`start`。检查本地 DDR、双向共享数据、PS 不能在 PL 正运行时撤销映射、实际时钟、在线核数、页号与两种内存容量。随后按[板端指南](PLATFORM.md)复测。记录至少 15 轮完整时间戳。优先比较同一负载、相同核数、同一缓存交接和计时口径。
4. 两种内核均需内建 ext4、OverlayFS、tmpfs 和对应的 PS 块设备驱动或模块。PS 必须支持预分配、独占锁和刷新。升级还需要独立挂载命名空间与 loop。用 `sudo unshare --mount --propagation private -- python3 -B sim/storage_test.py` 在隔离的开发环境验证临时镜像。测试使用真实 loop 设备，不要在运行 PL 的 PS 上做这项开发测试。
5. 在 `/etc`、`/usr/local`、`/persist` 和 `/root` 写入唯一测试文件，记录摘要。正常 `stop` 后执行 `fsck`，再启动验证文件、删除记录和 SSH 主机身份，检查 `/run`、`/tmp`、`/dev/shm` 已清空。用独立测试盘验证空间耗尽及恢复。测试私有模式、局域网 DHCP、名称冲突与 SSH 密钥拒绝。新板的系统验证和时序结果不得沿用 AC880 Pro 的数字。
