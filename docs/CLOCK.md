# MoreCore OS 的系统时间和板载时钟

**1.0 使用 PS 启动授时。** 带外设启动时，PL 在挂载持久盘及提供 SSH 之前从 PYNQ 取得 UTC。若 PS 内核确认已同步，`mcclock boot` 立即采用该样本并返回，跳过 RTC 读写。启动后不依赖 PS 供给节拍。RTC 仅供离线后备和手动诊断，电池与主电源断开后的保持能力未验，不影响本次软件交付。

分段验收中的每次正常重启都检查 `Clock source PS` 先于持久盘挂载。PS 在查询 PL 之前和之后分别记录 UTC 毫秒，PL 的读数应落在这个区间内或距其最近边界不超过 2 秒。采样窗口大于 5 秒时拒绝该记录。这个区间包含控制台和命令启动耗时，不能把中点估计当作精确的硬件时差。若 PS 暂未同步，先在 PYNQ 确认系统时间，再在 PL 执行 `mcclock sync`。该命令只对当前运行生效。

1.0 三套内核均关闭 `CONFIG_RTC_HCTOSYS` 和 `CONFIG_RTC_SYSTOHC`。验收附件中的 `sim/clock_boot.c` 直接运行启动和同步逻辑，将设备、时间和状态文件操作局限于测试内存。它检查已同步 PS 路径不会打开 RTC、三次采样选择最短时延、纳秒进位、拒绝重复启动和超时或无效样本的后备处理。在 Linux 上可从验收附件根目录执行以下命令，勿加 `-DNDEBUG`。

```sh
(
    set -eu
    work=$(mktemp -d)
    cc -std=gnu11 -O2 -Wall -Wextra -Werror sim/clock_boot.c -o "$work/clock-test"
    "$work/clock-test"
    rm "$work/clock-test"
    rmdir "$work"
)
```

测试中预期出现一次重复启动与一次未同步提示。最后的 `PASS` 表示各项断言都通过。该测试不会改变工作站时钟或访问板卡。

## 看时间

在 PL 的 SSH 或控制台内运行下面的命令。系统时间和 RTC 都用 UTC。登录终端的显示时区可单独设置，例如 `TZ=CST-8 date` 显示东八区时间。

```sh
mcclock
date -u
neofetch --compact
hwclock -ur
cat /sys/class/rtc/rtc0/name
cat /sys/devices/system/clocksource/clocksource0/current_clocksource
```

`mcclock` 的 System 行显示 Linux 当前时间，Source 行记录本次启动或上一次通过这个工具校时使用的来源。RTC 行是当前从板载芯片直接读出的整秒值，Timebase 行是 Linux 的计时器。直接用 `date -s` 或其他程序修改时钟不会更新来源记录。主机的 `./mcctl clock` 测的是 PL 处理器频率，单位是 MHz。

| 来源 | 含义 |
| --- | --- |
| `PS` | PL 主动读了 PS 的实时时钟，PS 内核当时报告时间已同步 |
| `RTC` | PL 接收了有效的 RTC 日历，并观测到秒数前进 |
| `manual` | 操作者显式指定 UTC 时间 |
| `NTP` | PL 侧的 BusyBox ntpd 完成了一次校时 |
| 带 `(unsynced)` 后缀 | 当前只有未经同步的控制器、旧启动记录、内核时间或镜像时间下界。脚本可检查 `/run/mc-unsynced` |

## 设定、校时和离线启动

正常启动时无须输入命令。PL 首先选择内核报告已同步的实时 PS 样本，随后是电压正常、日期有效且确实在运行的板载时钟。接着考虑已初始化的内核时间和未同步的 PS。两边均无可靠日期时，从镜像的 `SOURCE_DATE_EPOCH` 加本次启动经过的时间开始，明确提示未校时。这个下界可避免把系统内的开发文件全标成来自未来，但无法知道断电持续了多久。

* 在连接了管理设备的系统上，`mcclock sync` 只接受已同步的 PS 实时样本。旧服务提供的开机整秒只能做未同步的后备时间。
* 联网时可在 PL 运行 `mcclock ntp SERVER`，把 SERVER 替换为可信的局域网时间服务器。它使用一次普通 NTP 查询流程，未配置网络认证。系统不会自动访问公共时间服务器。
* 无网络时可通过控制台运行 `mcclock set YYYY-MM-DDTHH:MM:SSZ`，把占位符换成当前 UTC 时间。系统拒绝不存在的日期、早于镜像下界的时间以及 2100 年起的日期。
* `mcclock save` 显式将已确认的系统时间写入 RTC，并验证读回及走时。若系统仍带未同步标记，写入会被拒绝。1.0 不自动写入 RTC。
* `hwclock` 是精简兼容入口，支持 `-u`、`-r`、`-s`、`-w`。其中 `-s` 从 RTC 校系统时间，`-w` 是管理员直接写入 RTC 的操作。日常建议用带来源检查的 `mcclock save`。

开机校时在启动用户服务和挂载持久盘之前执行。运行期间不轮询 I²C 或 PS，也不周期性跳变系统时间。需要主动校时或改时区时，先结束依赖文件时间戳的构建。耗时使用 `CLOCK_MONOTONIC` 或 `CLOCK_MONOTONIC_RAW`。PL 的 64 位计数器、SBI TIME、Linux 定时器和调度节拍始终由 PL 维护。

## AC880 Pro 接线

板厂《AC880 开发板硬件功能和电路说明》印刷页 45–46，AC880-CB 2512030405 原理图第 1、14 页和 AC850-CORE 251210 管脚图相互核对。U38 是 PCF8563T，Y7 为 32.768 kHz 晶体，D15 将 BT1 备用电源和板上 3.3 V 供电隔离。INT 和 CLKOUT 未引出，不用它做 CPU 中断源。电路提供备用供电路径，电池是否安装和剩余容量须在具体板上核实。

| 接线 | PL 管脚 | 软件 |
| --- | --- | --- |
| PL_IIC1 SCL | L17 | 位 1 |
| PL_IIC1 SDA | M15 | 位 0 |
| PCF8563T | 两线共用 | Linux 七位地址 `0x51`，写地址字节 `0xa2` |

只驱动低电平或释放引脚，读回经过三级同步器。SBI 扩展 `0x09004d43` 的 FID 5 由 supervisor 调用，`a1` 固定为零。`a0=0` 采样引脚，`a0=4..7` 更新两个开漏输出并返回更新前的采样值。低两位中的 1 表示释放。旧位流没有此功能时驱动返回设备不可用。共享总线上的 EEPROM、音频和显示设备未声明为 RTC，驱动不会遍历地址。

Linux 通过 `sw/mc_i2c.c` 接入内核的 `i2c-algo-bit` 和 `rtc-pcf8563`。定制内核内建适配器，标准 Linux 6.6.76 从 initramfs 加载独立的适配器模块。两者都可在无 HP0、无 PS 存储服务的条件下通过 PL 读取 RTC。板型相关的引脚和设备树分别位于 `profiles/<板型>.i2c.xdc` 和 `profiles/<板型>.i2c.dtsi`。没有板载 RTC 的板型可以同时省略这两个文件。不要直接复用另一块板的引脚。

支持外设的启动方式还可通过 `MC_READ_CLOCK` 从控制器按需取时间。一次读取只返回秒、纳秒和同步标志，使用独立于应用缓冲区的原有设备请求通道。PL 选三次读取中往返最短且不超过 250 ms 的样本，按往返中点估计采样时刻。纳秒字段是传输精度，实际误差还包括时间源、通信和调度误差。协议保留旧启动字段和原有响应头。

## 验证范围

可以用附件中的 `examples/clock-offset.c` 在 PL 上只读测量两套 Linux 的时间差。在包含 `sw/mc_platform.h` 的目录，用原生 GCC 执行 `gcc -O2 -static -Isw examples/clock-offset.c -o clock-offset`，再运行 `./clock-offset`。工具连续取 31 个已同步的 PS 样本，记录每次往返的时间与 PL 区间中点减 PS 的结果。选用往返最短的样本减小调度误差，正数表示 PL 读数较快。此值也受时钟粒度和链路不对称影响。它只读两边时钟，不写系统时间，也不访问 RTC。

2026 年 12 月 18 日在 AC880 Pro 实板识别到 `rtc-pcf8563 0-0051`。首次读到的日期为 2022 年 4 月 19 日，早于镜像基准，离线系统正确标记为未同步。接入已同步的 PYNQ 后，在 PL 上依次执行 `mcclock sync`、`mcclock save`、`hwclock -ur`，保存并读回 2026 年 12 月 18 日 07:36:33 UTC。随后只用本地 DDR 启动，系统报告 `Source RTC`，读取 07:41:03 UTC。更换为 164.286 MHz 候选位流后，两个本地内核都再次选用 RTC。上述为供电状态下的独立走时和重启验证。整板断电后的电池保持尚未验证。

在对应版本源码中运行 `bash scripts/platform_qemu.sh`。AC880 Pro 的测试固件在 OpenSBI 中模拟总线应答、寄存器指针、日历读取和写回。包括 2040 年闰日、低电压、停走、SCL 持续拉低、器件缺失和无外设启动。另在隔离网络中将模拟机调慢 5 秒，再由 PL 侧 NTP 客户端校时。模拟器的 RTC 只用于短时功能测试，不模拟电池寿命和长期漂移。

实板验证应先保存工作并正常停止 PL。使用 `sudo bash platform.sh start-local morecore` 和 `sudo bash platform.sh run 'mcclock; hwclock -ur'` 检查离线来源和秒数。正常停机再切换原版 `start-local` 复核。仅重启 PL 时底板仍有电。验证电池还需在正常关闭两套系统后切断主电源，间隔一段已知时间再启动，第一次必须在无 PS 时间服务的模式下读取 RTC。全程避免带电切换电源或卡槽。
