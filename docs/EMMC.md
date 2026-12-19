# AC880 Pro 的 SD 和 eMMC

## 先确认接线

本页适用于 **AC880 Pro 的 AC850-CORE 核心板和 AC880-CB 底板**。标准版用 AC820-CORE。移植前对照实际丝印与装配版本。以下页码以板厂原理图图框和使用手册印刷页为准。

| 依据 | 结论 |
| --- | --- |
| AC850-CORE 251210 第 2、6 页 | SDIO0 的 MIO40–45 连接 U15。B0 连 SD，B1 连 U14 的四位 eMMC。控制信号为 `PS_SD_CD` |
| AC880-CB 2512030405 第 13 页 | J8 卡座第 9 脚直接提供 `PS_SD_CD`。插卡拉低，拔卡由核心板 R191 上拉 |
| 《AC880 开发板硬件功能和电路说明》第 15、27–28 页 | eMMC 标称 8 GB。插 SD 选 SD，空卡槽选 eMMC。两种介质共用控制器 |
| 同一手册第 23、42、60 页 | 调试 USB 口上的 CH9102F 对应 PS，CH340E 对应 PL，另有 JTAG。PS 串口为 115200 8N1，无流控 |

[TI TXS02612](https://www.ti.com/product/TXS02612) 负责通道选择。SDIO1 没有到 U14 的第二组线。两个介质会先后占用 `mmcblk0`。分区编号、容量及设备名都不能独立证明当前介质。**PYNQ 运行在 SD 时不得拔卡、切换复用器或尝试用 GPIO 强驱卡检测线。**

默认 ARM 系统将 `/` 和 `/boot` 放在 SD。先运行以下只读检查。

```sh
sudo bash platform.sh storage-info
findmnt -T /
findmnt -T /boot
lsblk -o NAME,TYPE,SIZE,FSTYPE,MOUNTPOINT
cat /sys/class/block/mmcblk0/device/type
```

## 供电与启动

AC880-CB 底板原理图第 12 页的 **S9** 选择主板 `VCC5P0` 的来源。DC 档接降压后的 `DC_5V`，USB 档接方口的 `USB_VBUS`。第 4 页的 J11 数据线直连 U6，USB 集线器、PS 串口和板载 JTAG 调试电路仍可由 USB 供电。因此 DC 供电时也能用 USB 数据线调试。仅切断主板电源不能保证调试电路已断电。

按厂商《AC880 开发板供电说明》第 1–3 页操作。切换 S9 或调整启动拨码前先正常关机，再拔下 USB 与电源。禁止带电切换。运行高负载 Linux 时推荐 DC 档和随板的 12 V 适配器。接好主电源后再连接 USB 方口数据线。

板上三位 **SW11** 才决定启动方式。以下仅适用于核对过的 AC880-CB 和 AC850-CORE，参见底板第 14 页、核心板第 6 页和 [AMD 启动引脚表](https://docs.amd.com/r/en-US/ug585-zynq-7000-SoC-TRM/Boot-Mode-Pin-Settings)。以开关本体标号和 ON 字样为准。第 3 位闭合将 MIO5 拉低，所以不能直接照抄逻辑电平表。

| 启动方式 | SW11-1 | SW11-2 | SW11-3 | MIO5/4/3 |
| --- | --- | --- | --- | --- |
| SD | OFF | ON | OFF | 110 |
| JTAG | OFF | OFF | ON | 000 |
| QSPI | OFF | OFF | OFF | 100 |

## 本板只读实测

用同一份维护内核、相同的 JTAG 档，插入 SD 时 `no-sd` 配置没有枚举到 MMC。正常停止并断电，取出 SD 重新上电后，`e0100000.mmc` 枚举到 `88A398`，用户区 7,818,182,656 字节（7456 MiB），两个启动区各 4 MiB。首、中、末位置读取成功。该结论只适用于已测样板。

| 已有分区 | 分区大小 | 文件系统 | 文件系统报告的可用空间 |
| --- | ---: | --- | ---: |
| p1 | 100 MiB | FAT | 72 MiB |
| p2 | 7355 MiB | ext4 | 6614 MiB |

FAT 中已有 `BOOT.BIN`、`uEnv.txt`、`zImage` 和 `system.dtb`。ext4 中有 `etc/fstab`、`sbin/init` 和 `usr/sbin/dropbear`，没有读到可以确认发行版的标识。两个分区都只读挂载并正常卸载。未验证该系统是否能独立启动，未修改 QSPI、分区表或分区内容。

在四位总线、设备树频率上限 25 MHz 下，ARM 以 `O_DIRECT`、每次 1 MiB 分别从用户区偏移 128、2176、4224 MiB 顺序读取 32 MiB，实测为 11.24、11.25、11.25 MiB/s。恢复 SD 启动后，在 PYNQ 上用相同偏移、块大小和直接读取方式复测。

| ARM 顺序读取的介质与接口 | 128 MiB | 2176 MiB | 4224 MiB |
| --- | ---: | ---: | ---: |
| eMMC，四位，25 MHz 上限 | 11.24 | 11.25 | 11.25 |
| SD，四位，50 MHz | 17.87 | 17.01 | 16.78 |

表中单位为 MiB/s。两次测试时钟和内核启动环境不同，只能比较当前配置的实际读取。未测写速、耐久性或更快的 eMMC 工作模式。当前 PYNQ 的 SD 根分区约 14.4 GiB，容量大于板载 eMMC 用户区。MoreCore OS 默认使用 SD 上的私有 ext4 镜像，无需改写板载存储。PL 文件读写还要经过 PS 服务与两侧文件系统，实测见[平台测量](OS-RESULTS.md)。两种介质均不用于内存扩展或交换。

## 用已有 eMMC 文件系统承载 PL

前提是 ARM 已经独立于卡槽里的 SD 运行，并且系统能看到 eMMC。若 PYNQ 根文件系统本身在 eMMC，`/var/lib/morecore/pl-system.ext4` 默认就在那里，使用 `storage-info` 复核即可。在另一种配置下，PYNQ 可从独立设备运行，eMMC 的数据分区挂在 `/mnt/emmc`。首次迁移前要让旧镜像可用，例如通过事先备份或由外部读卡器接入的系统盘。PS 不可能通过同一个卡座同时读 SD、写 eMMC。

下文命令用于 1.1。旧版镜像名为 `pl-data.ext4`。若旧版已选择 eMMC，先在原挂载位置执行[1.1 升级](QUICKSTART-1.1.md)，不要把旧镜像改名当作 1.1 盘。选择记录由两个版本共用，切换介质前应核实两版各自镜像的位置。

**使用已有的可信 ext4 挂载点**。先检查备份、文件系统与位置。下面的示例假定旧 PL 数据在 ARM 系统盘的默认路径。若 PL 尚未启动，省略停止步骤。

```sh
sudo bash platform.sh stop
sudo bash platform.sh fsck
findmnt -T /mnt/emmc
sudo bash platform.sh emmc-copy /mnt/emmc
sudo bash platform.sh storage-info
sudo bash platform.sh fsck
sudo bash platform.sh start
```

- `emmc-copy` 只复制现有 PL 镜像。它校验设备类型、eMMC 启动区存在性、挂载根、文件系统和可用量，检查独占锁和 loop 挂载。目标是 `/mnt/emmc/morecore/pl-system.ext4`。源和副本都做只读 ext4 检查，副本经过同步和 SHA-256 回读验证。已有同名目标时拒绝覆盖。原文件保留。
- `emmc-use /mnt/emmc` 选择用户已经检查过的同名镜像。仅在明确要使用这份数据时操作。启动密钥信息随镜像保存，请控制备份访问权限。
- 选择记录放在 ARM 的 `/var/lib/morecore/storage.json`。下次启动前必须先挂回同一个 ext4 文件系统。挂载丢失、介质不符、UUID 变化或路径被替换时，启动会失败，防止误写系统盘。
- 停机后可运行 `sudo bash platform.sh storage-host` 切回保留的系统盘副本。切换不会合并两份数据。需要保留后续更改时，先离线备份当前镜像。
- 正常数据通路始终由 C 服务 `mcservice` 负责。ARM 不同时挂载 PL 正在使用的镜像。此工具不会分区、格式化整盘、刷写 QSPI、修改 `fstab` 或改变启动拨码。

## 只读维护环境

该工具在 ARM RAM 中启动同版 PYNQ 内核，仅运行一个静态检测程序。它不启动 PYNQ 服务、SSH 或网络，不挂载任何存储介质。它要求 MMC 类型和两个 eMMC 启动区存在，给 Linux 块设备设置临时只读标志，读取分区与文件系统签名并抽查用户区首、中、末位置。报告中不会打印所读扇区的内容。没有识别出文件系统的区域也可能存有数据。

源码包在 `board/emmc/` 和 `scripts/emmc_probe.py` 提供构建输入。维护镜像使用这块板的 PYNQ 2.7 2025-12-31 版启动文件，单独生成，不能通用到其他版本。脚本会核对两个文件的 SHA-256。不要绕过版本检查套用别的板子的 DDR 初始化程序。

```sh
# 在 ARM 上编译。需要 glibc、libblkid 和 libuuid 静态开发库
gcc -std=gnu11 -O2 -static -s -Wall -Wextra -Werror board/emmc/probe.c -lblkid -luuid -o mcprobe
# 在开发机的 Linux 中，使用已核对的本机副本
# 需要 libfdt、fdtput、mkimage 和 Python 3
python3 -B scripts/emmc_probe.py image.ub mcprobe probe-out --boot-bin BOOT.BIN
(cd probe-out && sha256sum -c SHA256SUMS && sha256sum -c JTAG.SHA256)
```

### 从 JTAG 加载

1. 先保存应用数据，退出 PL 登录和计算任务，正常停止 PL 并检查存储。确认可以中断 ARM 后正常关机。断开所有供电，包括可能给板卡供电的调试 USB。记录原拨码，断电取出 SD。
2. 仅对 AC880-CB 上的 SW11，底板原理图第 14 页给出 `MIO5/4/3` 为 `000` 时的 JTAG 模式。实物 1、2、3 位对应 MIO3、4、5，前两位闭合接高，第三位闭合接低。按本板丝印和图纸核实后再操作。按上面的供电顺序上电并连接 USB 方口。
3. 在本机启动 AMD `hw_server`，确认只有目标板连接。先在生成目录复核 `JTAG.SHA256`，然后执行 `xsdb board/emmc/jtag.tcl probe-out`。它检查 JTAG 模式，运行匹配的 FSBL，核对 DDR 初始化交接点，再按 [ARM Linux 启动约定](https://docs.kernel.org/arch/arm/booting.html) 将镜像送入内存。遇到不匹配时停止检查。
4. 从 PS 串口读取 `MC EMMC PROBE PASS` 或 `INCOMPLETE`。无论哪种情况，维护程序最后驻留 RAM。下次启动前断电恢复原拨码及 SD。

JTAG 启动跳过 U-Boot，因此脚本在 FSBL 完成交接后检查寄存器，参照 [Xilinx U-Boot 2020.2 对 Zynq 的初始化](https://github.com/Xilinx/u-boot-xlnx/blob/xilinx-v2020.2/arch/arm/mach-zynq/cpu.c#L43-L55) 把 DDR 映射到低地址，并将 OCM 移到高地址。省略此步骤时本板在解压内核经过 `0x30000` 时进入数据异常。断电可恢复这些寄存器。

### C307 下载器和工具版本

本板的 C307 下载器配合 2026.1 工具直接扫描曾报 `incomplete IR length definition`。参阅[板厂兼容性说明](https://fpga.cn/doc/hs2)。已有可用工具时可跳过本节。源码包还提供一个免改固件的 Windows 兼容路径，通过已安装的 FTDI D2XX 驱动处理 C307 支持的 MPSSE 命令，再使用 [Xilinx Virtual Cable](https://github.com/Xilinx/XilinxVirtualCable) 连接 XSDB。它仅限本机调试，不随系统常驻运行。

以下操作仅用于已按上文断电取卡、进入 JTAG 的同型单板。先关闭其他占用下载器的工具，核对 USB 设备序号、板型和维护文件的 SHA-256。只在可信的单用户电脑使用。XVC 没有身份认证，连接者可以控制硬件。请保持监听地址为本机回环。每次运行只服务一个调试会话，默认期限 300 秒。需要 Windows 64 位 PowerShell 7.4 及以上版本、AMD 工具和已安装的 FTDI 设备驱动。

```powershell
# 第一个窗口，禁止硬件服务自行占用 USB 设备，禁用 GDB 监听
hw_server.bat -stcp:127.0.0.1:3121 -p0 -I300 -e "set auto-open-servers xilinx-null"

# 第二个窗口，必须使用本机所接 C307 的完整序号
$serial = Read-Host 'C307 serial'
pwsh -File board/emmc/c307.ps1 -Serial $serial -CheckOnly
pwsh -File board/emmc/c307.ps1 -Serial $serial

# 第三个窗口，先打开 PS 串口日志，再运行
xsdb.bat board/emmc/jtag.tcl probe-out local-xvc
```

若设备标识、启动模式或 FSBL 交接点检查失败，先排查硬件，不能绕过检查。脚本只核实下载器系列、XC7Z020 和 ARM DAP，无法从这些信息判断底板型号。使用结束后关闭本机调试服务。

### 可选的第二次只读检查

只有在首次探测已确认是上表中的 88A398 和完全一致的分区布局，且信任该介质的文件系统时，才使用 `board/emmc/inventory.c`。第二次检查先设置只读块设备，再用 `ro,nodev,nosuid,noexec,noatime` 挂载，ext4 额外使用 `noload` 以禁止日志回放。它只检查已知的系统文件，卸载后做三次直读，不会执行盘内的程序。不要将其用作陌生介质的通用检查工具。

```sh
arm-linux-gnueabihf-gcc -O2 -static -s -Wall -Wextra -Werror board/emmc/inventory.c -o mc-inventory
python3 -B scripts/emmc_probe.py image.ub mc-inventory inventory-out --boot-bin BOOT.BIN --inventory
(cd inventory-out && sha256sum -c SHA256SUMS && sha256sum -c JTAG.SHA256)
```

重新断电启动到 JTAG，用 `inventory-out` 替换 `probe-out`。确认串口最后输出 `MC EMMC INVENTORY PASS` 或 `INCOMPLETE` 以及 RAM 驻留提示后，再断电并恢复原卡、原启动设置。

### 串口和 U-Boot 备用方案

先把生成的 `MCRO.ITB` 作为新文件复制到 SD 启动分区根目录并核对 SHA-256。保留 `BOOT.BIN`、`image.ub` 和 `boot.scr`，不写持久环境。仅适用于允许切换空闲 SD 卡的相同硬件。优先采用上面的断电 JTAG 方案。

在 PS 串口中断 U-Boot 自动启动，确认处于 `Zynq>` 提示符后，把全部镜像读入内存。不得在已启动的 Linux 中拔卡。

```text
fatload mmc 0:1 0x10000000 MCRO.ITB
iminfo 0x10000000
```

核对文件字节数、说明、内核、RAM 盘及设备树三个 SHA-256 检查。出现错误即停止。只有确认所有读取已结束、提示符已返回、存储无挂载且板厂允许切换时才能移除 SD。后续命令只访问内存。没有把握时不要操作。

```text
setenv bootargs console=ttyPS0,115200 earlycon rdinit=/init ro clk_ignore_unused panic=0
bootm 0x10000000
```

### 常态部署的限制

[Zynq-7000 BootROM 支持的启动源](https://docs.amd.com/r/en-US/ug1283-bootgen-user-guide/Zynq-7000-SoC-Boot-and-Configuration) 包含 SD、QSPI 和 JTAG。使用 eMMC 作为常态存储需要独立的先导启动路径，例如板厂的 QSPI 引导配合 eMMC 根文件系统。维护镜像不能替代常态 PYNQ 系统。本版不会改写引导闪存。

迁移 PS 前要核对 `bootpy.service` 与 `resizefs.service`。参考 PYNQ 镜像中的两个脚本固定使用 `/dev/mmcblk0`。在另一介质上启动时，应在对应启动配置中禁止对错误设备的自动挂载和扩容，并用经过核实的文件系统标识指定根分区。不要根据 `mmcblk0p2` 这个名字决定扩容目标。
