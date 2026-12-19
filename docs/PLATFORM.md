# MoreCore OS 1.1 · 双 Linux 平台

<img src="../assets/morecore-os.svg" alt="MoreCore OS" width="112">

AC880 Pro 上的 ARM 继续运行 PYNQ，PL 的 26 个 RV32IMAFD 核独立启动 Linux 6.6.76。PS 管理位流、启动、内存授权和持久化镜像。PL 自己调度进程、挂载 ext4、申请 DHCP 租约并接受 SSH。关闭浏览器、Notebook 或控制台不会终止 PL。

| 工作 | 执行位置 | 数据路径 |
| --- | --- | --- |
| 下载位流、检查身份、启动和停止 | PYNQ、`platform.sh`、`mcctl` | AXI GP0 寄存器与启动页缓冲 |
| 普通用户内存 | PL Linux 分页器 | 本地 DDR 或经 HP0 访问 PS 授权页 |
| 应用程序、原生编译、本地矩阵计算 | PL Linux 用户进程 | 普通指针和文件，可在本地模式运行 |
| 实时时钟 | PL 的 `mcclock` 在挂载 SD 前读取 PS 的 UTC 样本 | PL 自行维持运行计时，可选的 RTC 为离线后备 |
| 连续计算缓冲区 | ARM 的 `mcps`、PL 的 `/dev/mcshm` | HP0 直接映射，显式交接缓存所有权 |
| 并行内核 | PS 原生 `libmorecore.a` 和 PL 原生 `mcworker` | 共享描述符、序号和完成通知 |
| 持久存储与两张虚拟网卡 | PS 原生 `mcservice` 和 PL 内核驱动 | 独立的块请求队列、网络收发环 |
| 局域网主机名、SSH 和命令行 | PL 用户空间 | `mcname`、Dropbear、BusyBox |

## 直接使用

同一局域网的电脑可用以下命令连接。PL 使用单独的 Ed25519 主机密钥。首次连接前通过 PS 控制台核对指纹。

```sh
ssh root@morecore.local
# 支持 LLMNR 或 DHCP 名称解析的客户端也可以使用
ssh root@morecore
```

```sh
neofetch
mcclock
df -h / /tmp /dev/shm /persist
head -4 /proc/meminfo
mcbuf status
cat /sys/devices/system/cpu/online
```

`neofetch` 指向小型静态 RV32 程序 `mcfetch`。它按需读取实际在线核数、设备树时钟、可用内存、共享池和挂载点。小终端自动收窄。可选 `--compact`、`--no-color`、`--color` 和 `--logo`。终端图案和 SVG 共用 `sw/mc_logo.h` 的像素网格。

大文件用 `scp -O ./input.bin root@morecore.local:/persist/`，本镜像提供传统 SCP。使用 `ssh root@morecore.local 'cat /persist/input.bin' > copy.bin` 也可传输。需要完整的 SFTP 服务时须另行构建。

## PL 本地应用

`mcclock` 显示系统 UTC、上一次校时来源、板载时间和走时计数器。离线模式和电池失效处理见[系统时钟](CLOCK.md)。在 PL 终端运行以下测试即可同时验证不规则矩阵和两种核数的方阵。

```sh
mcgemm test
mcgemm 127 37 91 4 3
mcgemm 416 416 416 13 6
mcgemm 416 416 416 26 6
mcgemm 104 104 104 auto 1
```

前三个参数依次为 M、K、N，随后为工作线程数和重复次数。从 0.2.0-rc2 开始，线程数也可填 `auto`，按估计工作量和允许的 CPU 集合选取，实际选择见 `workers`。已知核数更合适时直接传数字。每次 `call_us` 包含 PL 内的输入打包、调度、乘加和写回到行优先数组。首次调用包含按需分配物理页的成本。`setup_us` 和 `close_us` 分别是线程及工作区的创建和回收开销。单次用完即关闭时，三项相加。输入生成和独立参考校验单列在测量区间外。所有重复都修改输入并逐项校验输出。详见[原生计算库](PORTING.md#pl-原生矩阵库)。

## 内核与指令兼容性

每个核支持 RV32IMAFD、Zicsr、Zifencei 和 Sv32。**M 扩展**包含四条整数乘法和四条整数除法、余数指令。每核有乘法器，26 核共享四个整数除法器。Linux 下运行 `rv32m` 可在每个允许的 CPU 上检查 HWCAP、随机数、除零、溢出和有符号边界。26 个核合计 33,280 对输入、266,240 项结果。正式架构认证范围更广。

**M 特权态**是另一项功能。MoreCore 从原版开始由 PL 逻辑直接实现 SBI，内核运行在 S 态，应用运行在 U 态。此版本不提供可装载任意 M 态固件的环境。上游 Linux 可直接使用这套 SBI。编译用户程序时使用 `rv32imafd_zicsr_zifencei` 和 `ilp32d`，程序不能要求 C 压缩指令、V 向量指令或 RV64。

| 在已加载且空闲的 PL 上启动 | 内核 | 普通内存 | 设备及用途 |
| --- | --- | --- | --- |
| `sudo bash platform.sh start` | 6.6.76-morecore，25 Hz | 本地优先，可用 PS 扩展 | 默认，内建板级驱动 |
| `sudo env MC_TICK_HZ=100 bash platform.sh start` | 6.6.76-morecore，100 Hz | 同上 | 需要更高周期节拍时使用 |
| `sudo env MC_LINUX=upstream bash platform.sh start` | 无源码补丁的 6.6.76，100 Hz | 标准分配策略，可用 PS 扩展 | 从 initramfs 加载独立 GPL 模块，支持存储、双网口、SSH 和计算 |
| `sudo bash platform.sh start-local` | 同一份无源码补丁的内核 | 仅本地 256 MiB | 可加载 PL I²C 模块，使用控制台，无 PS 外设服务 |
| `sudo bash platform.sh start-local morecore` | 6.6.76-morecore，25 Hz | 仅本地 256 MiB | 内建 PL I²C，控制台、RTC 和本地应用，无 HP0 设备 |

切换前先执行 `sudo bash platform.sh stop`。需要先加载本版位流时将 `start` 改成 `boot`，将 `start-local` 改成 `boot-local`。独立模式可直接编译和使用 ARM 上的 `mcctl`，无需先创建密钥或存储。它仍需 PYNQ 完成位流下载和启动。

上游模式的板级模块使用标准外置模块接口，`/proc/modules` 会显示 `mc_platform` 和 Linux 的 `O` 标记。启动完成后禁止加载更多模块。原版独立模式的 initramfs 内无此模块。两者都使用 MoreCore 的静态 RV32 用户空间。这里验证的是 Linux 内核及用户态 ABI，现成桌面发行版仍须匹配 ISA、ABI、资源和驱动。

## 在一块新的板上安装

先确认板型、DDR3 接线、MIG 和时钟与发布包完全匹配。其他板参见[移植说明](PORTING.md)。首次安装需要与 ARM 运行内核匹配的构建目录、GCC、make、systemd、iproute2、e2fsprogs、OpenSSH 工具、TUN 和 macvlan。PYNQ 的 Python 路径来自 `board.conf`。镜像内没有用户私钥和通用登录密码。

1. 在电脑上核对发布包 SHA-256。把运行包和自己的 **Ed25519 公钥** 复制到 ARM。保留私钥在电脑上。
2. 在 ARM 的 `~/morecore/` 下解压，保留原始 `current` 和已有的 `platform` 链接。以下命令使用 1.1.0 的独立版本目录。
3. 先完成存储和公钥配置。确认 FPGA 可替换后再执行 `boot`。该命令会替换当前 PL 设计并清空易失内存，保留 ARM Linux 和 SD 引导分区。

```sh
cd ~/morecore/morecore-os-1_1_0-ac880-pro
bash platform.sh verify
sudo bash platform.sh storage-plan auto
sudo bash platform.sh setup ~/workstation.pub auto
sudo bash platform.sh boot 64 lan 512
sudo bash platform.sh status
sudo bash platform.sh run 'cat /run/ssh/host.pub' | ssh-keygen -lf -
```

`setup` 在 ARM 编译驱动、C 服务、静态库与工具，默认使用 `/var/cache/morecore/$(uname -r)` 的内核构建副本。可通过 `KDIR` 指定准备好的树。首次安装用 `auto` 根据剩余空间建盘，省略大小时采用板型配置的 `DISK_MIB`。已有登录公钥或待迁移的 1.0 盘时请按下面的升级方法操作。替换登录公钥可用 `sudo bash platform.sh authorize ~/new.pub`，将在下次启动生效。只传公钥，不要复制私钥。请在可信 ARM 上执行经过校验的包，包及其板型配置将以管理员权限运行。

本次实测使用 64 MiB 连续池和 512 MiB 普通扩展，启动前 PS 需有超过 704 MiB 可用内存。板型默认值为 32 和 192，PS 余量不足时可试 `boot 32 lan 192`。如需先做空载硬件检查，用以下三条命令替换 `boot`。测试只在 PL 空闲时运行，使用专用的 1 MiB 测试窗口。

```sh
sudo bash platform.sh load
sudo bash platform.sh check
sudo bash platform.sh start 64 lan 512
```

### 保留现有安装升级或回退

按[1.1 安装与迁移](QUICKSTART-1.1.md)分目录安装。新目录的 `build` 只构建 PS 工具和驱动。先导出旧系统内存中的改动，正常停止旧版并在旧目录执行 `fsck`。离线异机备份后，在新目录执行 `sudo bash platform.sh storage-migrate auto`。这个步骤只在从 1.0 升级时执行一次。已有 1.1 盘时使用 `storage-info` 核对路径。启动后用 `status` 检查时钟、核数、共享池、持久盘、IP 和主机指纹。

回退时，从正在运行的版本目录正常停止并检查磁盘，再从保留的旧目录启动。**1.0 和 1.1 的磁盘独立，迁移后的更改不会互相同步。** 保持 `current` 指向原版独立环境。若 PL 还在运行，启动器会保留存储服务供诊断，不能直接覆盖位流。

### 生命周期和恢复

- `boot` 下载位流并启动，`start` 复用已经加载且空闲的同版位流。参数依次是连续池 MiB、`lan` 或 `private`、普通扩展内存 MiB。仅在启动时切换容量。
- `sudo env MC_TICK_HZ=100 bash platform.sh start 16 private 96` 使用 100 Hz 内核。默认 25 Hz，26 核配置的 `nohz_full=10-25` 让单任务核可停周期节拍。100 Hz 配置为 `2-25`。两者使用同一硬件时钟。默认启用 `skew_tick=1`，错开仍需周期节拍的各核中断，减少同时争用。
- `sudo bash platform.sh console` 接入 PL 控制台，按 **Ctrl+]** 分离。串口管理命令共用控制台锁。日常工作优先用 SSH。
- 保存数据并退出 SSH 和原生计算客户端后，在 ARM 执行 `sudo bash platform.sh stop`。它同步、卸载、等待 SBI 停机，随后停止后端、移除临时网卡并归还 PS 内存。再用 `sudo bash platform.sh fsck` 做只读检查。
- 如果提示挂载忙，先通过控制台关闭占用文件的程序。中断管理脚本不会自动拆除仍在使用的 DMA 映射。可用 `sudo journalctl -u morecore-io.service`、`sudo bash platform.sh status` 和控制台诊断。
- 在 `mcps` 附着时，禁止直接替换 FPGA、运行旧版 `run.sh`、复位 PS 或强制卸载模块。PL 正在使用 PS 物理页。需要回退时，正常停止并确认 `/sys/module/mcps` 消失，再进入 `~/morecore/current` 运行原版流程。
- PYNQ 的启动配置保持原样。PS 重新上电后需再次执行 `sudo bash platform.sh boot`。PS 断电会影响 PL。两个 Linux 有独立内核，存储、扩展内存和网络依赖 PS 提供服务。

### 控制台积压与恢复

从带控制台超时保护的位流起，PL 的 SBI 控制台最多等待 8,192 个 CPU 周期。若 4,096 字节的发送队列持续满，保留已排队内容，丢弃后来的诊断字节，等有空位再恢复。网络、文件写入与内核日志环形缓冲区有各自的通道。可以在 PL 上运行 `dmesg` 查看尚未被覆盖的内核日志。

在 PS 上用 `sudo ./mcctl status` 查看本次启动的 `console_dropped`，`2047+` 表示计数达到上限。GP0 的 DEBUG 高 11 位保存计数，CHARIO 的第 9 位只在丢失后的第一个有效字节上置位。即使计数已满，`guest.py` 也会拒绝途中丢失字节的回执。回执不完整时，命令可能已执行，请先核对操作结果。旧版 0.1.0 硬件没有保护和计数，若输出积压可在原软件包目录运行 `sudo ./mcctl console 2 </dev/null` 读出积压内容。该命令超时退出的返回值为 124。

在确认没有其他人在使用控制台后，可以在支持保护的新版本上执行以下独立测试。它会让发送队列保持满载，检查 SSH 服务标识、PL 时间基准、临时文件摘要和所有核的整数乘除。测试会使本次启动的丢字节计数达到上限，需要在全新启动上运行。完整 SSH 登录和持久文件跨启动核验另测。

```sh
sudo env XILINX_XRT=/usr /usr/local/share/pynq-venv/bin/python -u oscheck.py --console 30
```

### 网络

管理链路固定为 PS `mcps0` 10.88.0.1/30 和 PL `mc0` 10.88.0.2/30。内部 TAP 使用 15360 字节 MTU，外部网卡保留 1500 字节。私有链路只在两端之间使用，无须交换机支持大帧。私有模式可经 PS 跳转，使用 `ssh -J xilinx@pynq root@10.88.0.2`，公钥验证仍在 PL 完成。必要时用 ARM 的实际用户和地址替换跳板名称。

`lan` 模式在 PS 创建独立的 `mclan0` macvlan，保持原有物理网卡的地址、路由和 GRO 设置。PL 的 `eth0` 带独立 MAC，通过 DHCP 获取地址。PL 发布 IPv4 的 [mDNS](https://www.rfc-editor.org/rfc/rfc6762) 名称 `morecore.local` 和 [LLMNR](https://www.rfc-editor.org/rfc/rfc4795.html) 单标签名 `morecore`，只回答自身地址。检测到重名会停止相应名称的发布。检查 `cat /run/dhcp.log /run/mcname.log`。局域网须允许同一物理口的多个 MAC、DHCP 和相应组播。客户端禁用组播解析时可通过 PS 的 `status` 查看 PL IP。域名用于发现，身份验证以 SSH 主机密钥为准。

默认 `MC_NET_OFFLOAD=auto` 在支持的路径启用 TCP 分段和校验和卸载。PL 将局域网入口的上层协议处理交给 CPU 2，私有网卡沿用接收线程所在的核。`/sys/module/mc_platform/parameters/rx_batch` 控制每次处理的 16 KiB 槽数，范围 1–8，默认 4，已开始的帧会完整处理。用 `sudo env MC_NET_OFFLOAD=private bash platform.sh start 32 lan 512` 可仅在私有链路启用 PL 发送卸载，`vnet` 只停用 PS 对相邻 LAN 数据段的额外合并，`off` 可在两条链路均关闭 PL 发送卸载。诊断时先正常停止 PL。LAN 的原始套接字仍使用包头元数据来接收主机已经合并的帧。

首次启动 `lan` 时 PS 按物理网卡地址生成本地管理的单播 MAC，保存在 `/var/lib/morecore/lan.mac`。即使 PYNQ 下次冷启动为物理网卡选择了新地址，PL 也会沿用原地址。DHCP 租约由路由器决定，固定 MAC 不保证 IP 不变。批量部署时只复制发布包，每台设备分别运行 `setup`，避免复制该文件和 PL 主机私钥。需要指定 MAC 时先正常停止 PL，由 PS 管理员把一个在本网段唯一的本地单播地址按 `02:xx:xx:xx:xx:xx` 格式写进该文件，设为 root 所有且权限 0600。

## 文件系统与内存

| 位置 | 容量与用途 | 重启后 |
| --- | --- | --- |
| `/` | OverlayFS，内存基础系统加 ext4 可写层 | 新增、修改、重命名和删除均保留 |
| `/tmp` 和 `/dev/shm` | 两个独立 tmpfs，各 32 MiB 上限 | 清空 |
| `/persist` | `/dev/mcd0` ext4 的数据子目录，兼容旧盘目录结构 | 保留 |
| `/root` | `/persist/root` 绑定挂载 | 保留 |
| `/run`、`/var/run` | 同一个 8 MiB tmpfs，含本次启动的登录公钥和 DHCP 信息 | 重新生成 |

以上为带 PS 服务的启动方式。独立模式仍使用 48 MiB 易失根。BusyBox 的 `df -h / /persist /root` 显示同一块盘的容量，三个数不能相加。ext4 元数据、日志及保留空间会使可用量小于文件大小。tmpfs 上限按需使用。设备、进程和内核视图均由内核生成。基础文件第一次修改时复制到 ext4，修改过的路径会遮住后续镜像的同名内容。不要在运行时直接操作 OverlayFS 的底层目录。

PS 默认通过独占锁打开 `/var/lib/morecore/pl-system.ext4`，块设备以 512 字节扇区寻址，单次最多 128 KiB。有序处理读写、FLUSH 和 FUA，持久化请求由 ARM 执行 `fdatasync`。使用 `sudo bash platform.sh storage-info` 确认实际设备与镜像路径。默认 PYNQ 使用 SD。AC850-CORE 的 eMMC 与 SD 卡共用同一硬件通道，切换前先阅读[介质检查和迁移](EMMC.md)。运行时不能同时在 PS 上挂载、修改、缩容或检查镜像。正常停止后可直接备份整个文件，备份包含 PL 主机私钥，应按机密数据保护。

| PL 物理地址 | 最大范围 | 所有者及用途 |
| --- | --- | --- |
| `0x80000000–0x8fffffff` | 256 MiB | 本地 DDR，Linux 镜像从 `0x80400000` 开始 |
| `0x90000000–0x9bffffff` | 192 MiB | PS 内核按页授权，PL 独占的普通 Linux 内存 |
| `0x9c000000–0x9fffffff` | 64 MiB | PS CMA 连续共享区，头 1 MiB 为控制和 I/O |
| `0xa0000000–0xb3ffffff` | 320 MiB | 超过 192 MiB 的普通扩展页，绕开共享区 |

普通扩展支持 0、32、64、96、128、160、192、256、320、384、448、512 MiB。连续池支持 2、4、8、16、32、48、64 MiB。两个容量独立选择，默认 192 + 32。PS 会预检可用量，预留 128 MiB 余量，分配仍可能因 CMA 碎片或系统压力失败。可减小连续池重试。普通扩展由 PS 驱动申请、清零并独占映射，最多 131,072 个 4 KiB 页。PS 内核持有转换表，HP0 端缓存 64 项，连续共享区绕过查表。未授权的外部访问不会回绕到本地 DDR。

例如，在 PL 已正常停止且当前版本的位流仍加载时，`sudo bash platform.sh start 32 lan 512` 启用 768 MiB 普通物理内存，另有 32 MiB 共享窗口。ARM 侧需要 544 MiB 的内存授权，启动时还须留出至少 128 MiB。`sudo bash platform.sh check 512` 在停机状态下用 1 MiB 共享窗口检查第二段起点、转换表的高位以及最后一个页。默认 `check` 只申请 1 MiB 普通扩展做基本检查。普通内存的授权量在启动时设置，池内的连续缓冲区可以在运行中动态申请和释放。

PL 的 `MemTotal` 包含普通扩展，扣除了引导区、内核和页管理开销。独立的共享窗口从普通内存中排除。默认不配置 SD 交换。接入 PS 时的 `kernelcore=252M` 把高端扩展页放入 ZONE_MOVABLE。在 MoreCore 优化内核中，匿名页首次写入和写时复制优先尝试本地页，低于约 24 MiB 余量时直接回到标准分配器。页缓存和带 `MADV_SEQUENTIAL` 提示的匿名缓冲区优先使用可移动区。该策略在分配时生效，未实现后台逐页热度追踪。可这样用真实页号和逐字校验检查分配结果。

```sh
mcmem 16 2
mcmem 16 2 stream
mcmem 8 8 zero
mcmem 8 8 stream-zero
mcmem 300 4
mcbuf test
mcbuf 8
mcbuf latency
```

`mcmem` 的 `zero` 和 `stream-zero` 模式先逐字写入、读回并检查页号，再用 `MADV_DONTNEED` 丢弃数据。每页只写一个字触发重新分配，随后检查其余 1023 个字均为零。`reused` 是新旧两次分配中重复使用的物理页数。

`mcbuf latency` 用同一个 4 KiB 连续缓冲区反复向 ARM 提交求和，连续 256 次、间隔 20 ms 再测 128 次。每次修改首字并验证全部数据的和，报告从 PL 发起 ioctl 到收到应答的中位、95 分位和最长时间。等待间隔不计入往返时间。

## 原生计算与 PYNQ

在 ARM 包目录执行。原生程序无需启动 Python、NumPy 或控制台会话。

```sh
sudo ./board/platform/mccompute 4 26 64
sudo ./board/platform/mcverify 26
sudo ./board/platform/mcmatrix 416 13 team
sudo ./board/platform/mcmatrix 416 26 team
sudo bash platform.sh matrix 104 26 team 12
sudo bash platform.sh compute 4 26 64
```

`mccompute` 指定 MiB、工作核数和每个元素的循环次数。每次打开一个连续区，连续执行两次不同输入并校验全部输出。计时分别报告计算、释放缓存行、PS 往返及含 ARM 填充和校验的耗时。仅用 `million_updates_s` 比较相同整数算子。

`mcmatrix` 在 PL 上执行两次有符号 16 位方阵乘法。ARM 用行优先的独立实现核验每个 32 位结果。比较 13 核与 26 核时，可以同时看 `compute_ms` 和 `total_ms/2`，后者分摊了打开与关闭、两次输入打包、传输、计算和输出还原的开销。工作核数始终按传入值设置。小任务中唤醒和同步成本可能高于增加工作核带来的收益。参见[实板结果](OS-RESULTS.md)。

最后一个矩阵命令把 12 对独立的 104 阶方阵合为一次提交。`BATCH PASS` 中的 `ms_per_matrix` 用完整会话的时间除以两批的矩阵总数，不含参考计算和核对结果的时间。批量任务在 C 中使用 `morecore_matrix_batch_bytes`、`morecore_matmul_batch`，在 PYNQ 中可运行 `mc.matrix(n=104, cores=26, jobs=12)`。每批结果的所有元素都在 ARM 端比较。输入数量不会改变指定的工作核数。

同一程序重复提交时尽量复用上下文。零散的 104 阶任务可选 13 核，208 阶及更大的常用尺寸建议先测 26 核。可用 `matrixbench.py` 在本板复测，以实际尺寸和并发负载做选择。

在准备输入时已知道核数，可用 `morecore_open_team(ctx, bytes, harts)` 提前唤醒线程并与 ARM 打包重叠。每次准备和任务结束时，相关线程最多轮询约 32 ms。关闭会话立即释放映射与共享内存，仍在等待的线程只检查本进程的任务标志，后续会话可复用剩余等待时间。关闭操作不会延长这个期限，超时后线程通过 futex 休眠。分发线程结束计算后最多轮询约 2 ms 等其他核完成。普通 `morecore_open` 保留按需唤醒。`mcmatrix` 默认采用 `team`，用 `sleep` 可对照常规路径。两个入口允许后续任务改变核数。

应用链接 `board/platform/libmorecore.a` 并包含 `morecore.h`。通过 `morecore_open` 申请 4 字节整数倍的长度，用 `morecore_data` 获取映射指针。可调用 `morecore_affine` 或 `morecore_saxpy`，后者把同一缓冲区的前半段当作 x，后半段当作 y，执行单精度融合乘加。自定义接口见[移植说明](PORTING.md)。调用期间只允许一个控制器，失败后关闭上下文。任务完成前 ARM 不得访问数据指针。PL 应用可独立使用 `/dev/mcshm` 上的 `MC_ALLOC`、`mmap`、`MC_SYNC`、`MC_SUBMIT`。最后一个映射和文件引用释放后才归还连续区。

默认矩阵算子可以直接接收自己程序中的两个行优先 `int16_t` 数组，返回行优先的 `uint32_t` 结果，保留有符号点积的低 32 位。三个数组均位于共享窗口以外，每个数组有 `n*n` 个元素。下面的函数可与 `board/platform/libmorecore.a` 链接。连续计算同阶矩阵时，循环调用 `morecore_matmul` 即可复用映射和工作线程。最后一个参数也可以传入 `struct morecore_matrix_time *` 读取各阶段耗时。

```c
#include <errno.h>
#include <stddef.h>
#include "morecore.h"

int multiply(unsigned n, unsigned harts, const int16_t *a, const int16_t *b, uint32_t *c)
{
    struct morecore *ctx;
    uint32_t bytes = morecore_matrix_bytes(n);
    if (!bytes) { errno = EINVAL; return -1; }
    if (morecore_open_team(&ctx, bytes, harts)) return -1;
    int rc = morecore_matmul(ctx, harts, n, a, b, c, NULL);
    int saved = errno;
    int closed = morecore_close(ctx);
    if (rc) { errno = saved; return -1; }
    return closed;
}
```

PS 的 DMA 映射与 PL 的缓存没有硬件一致性。PL 用 SBI 扩展 `0x09004d43` 逐行回收脏数据并等待 AXI 写响应。控制描述符与发布序号分隔缓存行，读写方只在交接后访问缓冲区。超时的请求会隔离相关缓冲，避免过期写入命中新分配。可参考 [Linux DMA API](https://docs.kernel.org/core-api/dma-api-howto.html)。

完整包中的 `MoreCore-OS-1.1.ipynb` 使用 `/home/xilinx/morecore/morecore-os-1_1_0-ac880-pro` 和对应清单摘要，适合保留多版安装的 PYNQ。运行包内部的 `MoreCore-OS.ipynb` 也指向对应版本目录。可在运行第一格前将环境变量 `MC_RELEASE_ROOT` 设为该版本目录的上级绝对路径。用 `mc.storage()` 查看存储信息。若不确定，先用 `sudo cat /run/morecore-platform/owner` 确认运行版本。

首次下载和关机操作默认注释。`mc.memory()` 直接向运行中的 PL 查询扩展容量 `ram_mib`、连续池总量 `pool_mib` 和可用量 `free_kib`。示例会按连续池余量选择 416 阶或 256 阶。管理器的 `mc.compute()` 和 `mc.matrix(n=416, cores=26)` 调用上面的 C 程序。大块数据不经过 Python 或串口。

## 复测

在空闲的 ARM 板上，从发布包目录运行。测试读取 PL 配置和实际内存地址，检查全部八条 RV32M 指令、浮点、虚拟内存、同步、共享池、原生计算和管理网络。大内存压力测试会占用大部分空闲内存，先退出其他计算工作负载。

```sh
. ./board.conf
sudo env XILINX_XRT=/usr "$PYNQ_PYTHON" -B oscheck.py --large --io
sudo env XILINX_XRT=/usr "$PYNQ_PYTHON" -B retest.py --repeat 15 --raw
sudo env XILINX_XRT=/usr "$PYNQ_PYTHON" -B matrixbench.py --measure > teams.csv
sudo env XILINX_XRT=/usr "$PYNQ_PYTHON" -B matrixbench.py --measure --batch > batches.csv
python3 -B matrixbench.py teams.csv
python3 -B matrixbench.py batches.csv
```

若要强制校验 PL 到 PS 的硬件中断，在支持此中断的板型上增加 `--require-fabric`。`sudo bash platform.sh status` 会显示中断启用状态和已确认事件数。可用 `sudo env MC_PS_IRQ=off bash platform.sh start` 关闭这个方向的中断，验证定时查询回退。

`--io` 分别在 `/persist` 和 `/` 校验直接读写。确认挂载和可用余量后创建 8 MiB 临时文件，打开后立即从目录取消链接，写入后执行 `fdatasync`，直接回读并校验。测试还会在 PS 私有地址临时监听一个 TCP 端口，由 PL 连接，双向传输各 8 MiB 并逐字核对。数据由两端的原生 `mcio` 程序处理，Python 只启动测试和读取结果。

可在与 PL 直连同一局域网的电脑上用 PowerShell 7.4 以上版本测量 TCP 吞吐。先核对 PL 的主机密钥，确认 `ssh root@morecore.local` 可以用密钥登录。从解压目录运行 `./LanBench.ps1 -Repeat 7`，也可用 `-Board` 指定 PL 的 IPv4 地址。需要独立的密钥或主机列表时可传 `-IdentityFile` 和 `-KnownHostsFile`。SSH 只启动单次测试。PL 在该会话的本地 IPv4 地址监听一个临时端口，只接受来自同一客户端地址的连接，45 秒自动超时。每轮传输两次 8 MiB 合成数据，电脑核对 SHA-256，PL 逐字校验。计时不包含校验时间。普通 TCP 测试数据不加密，请仅在可信局域网运行。

构建、修改内核、增加板型和参考算子的步骤见[移植说明](PORTING.md)。
