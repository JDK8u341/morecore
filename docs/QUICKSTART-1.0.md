# MoreCore OS 1.0.0 · AC880 Pro

本包适用于 AC850-CORE 核心板与 AC880-CB 底板组合，位流为 hp26yz2。PL 上的 26 个 RV32IMAFD 核独立运行 Linux、编译器与应用。PS 运行 PYNQ，提供启动管理、DDR、SD 存储、网络和开机授时。换板先核对硬件配置。只在自己的工作站和板卡上使用本包，另行分发前请核实所用第三方 IP 的授权。

## 先看这里

- 已有这套系统时，在同一局域网的电脑使用 `ssh root@morecore.local`。支持单标签解析时也可以用 `ssh root@morecore`。首次连接须通过 PYNQ 核对主机指纹。实际地址由 DHCP 分配。
- 在 PL 运行 `neofetch`、`mcclock`、`mcbuf status` 和 `df -h / /tmp /root /persist`。重要文件放 `/root` 或 `/persist`。根目录和 `/tmp` 在内存中，正常重启后也会清空。
- PYNQ 管理入口为 `MoreCore-OS-1.0.ipynb`。将它放到 PYNQ 的 Notebook 目录下，运行包按原名解压到 `/home/xilinx/morecore/`。其他路径在运行第一格代码前设置环境变量 `MC_RELEASE_ROOT` 指向存放版本目录的绝对路径。启动和停机单元默认注释，避免打开 Notebook 就替换位流。
- 电脑可直接打开同目录的 `MoreCore-OS-1.0.html` 查看性能和分段验收。详细测试方法在 `验收记录.md`。解压 `morecore-qualification-hp26yz2-1_0_0.zip`，进入同名目录，用 Python 3.10 以上执行 `python3 -B scripts/replay_100.py` 或 `py -3 -B scripts/replay_100.py`。无需联网或接板。
- `morecore-os-1_0_0-ac880-pro.zip` 是 PYNQ 运行包，含三套 Linux 启动内核、位流和板端管理程序。对应离线源码是 `src-morecore-os-1_0_0-ac880-pro.zip`。PL 原生编译器及源码独立存放在 `native/`。无需原工作站的缓存目录。

## 新板安装

先核对完整包的外部 SHA-256。在解压目录运行 `sha256sum -c SHA256SUMS`，或者在 Windows PowerShell 中运行 `./Verify.ps1`。只把运行包和自己的 Ed25519 **公钥** 传到 ARM。不要传入自己的私钥。已有部署应按照下节升级。新板首次安装前，确认 PYNQ 内核构建目录、PS 网卡、器件和 DDR 接线与该板匹配，FPGA 空闲且可以替换。以下命令均在 PYNQ 终端内执行。

```sh
mkdir -p ~/morecore
cd ~/morecore
unzip -n ~/morecore-os-1_0_0-ac880-pro.zip
cd morecore-os-1_0_0-ac880-pro
bash platform.sh verify
sudo bash platform.sh setup ~/workstation.pub 512
sudo bash platform.sh boot 64 lan 512
sudo bash platform.sh status
```

最后一个命令显示 PL 主机指纹。满配需要 PS 有超过 704 MiB 可用内存，其中 512 MiB 用作 PL 普通内存，64 MiB 用作连续共享窗口，至少保留 128 MiB。实板满配时 PS 的连续内存余量 `CmaFree` 为 0。PS 还需要为其他 PYNQ 应用分配连续内存时，可在正常停机后用 `start 32 lan 512`。若 PS 整体资源较少，初次启动可用 `boot 32 lan 192`。运行包不带你的密钥或持久盘镜像，不修改 PS 开机配置。PS 重新上电后进入同一目录执行对应的 `boot` 命令，已有安装不要重复执行 `setup`。

### 开机后快速排查

| 现象 | 先检查什么 |
| --- | --- |
| 能登录 PYNQ，不能解析 PL 名称 | 用当前版本目录的 `sudo bash platform.sh status` 查看 PL 的 `eth0` 地址和主机指纹。确认工作站和开发板在同一局域网，交换机允许同一口出现两个 MAC。若 IP 登录成功，单独排查 mDNS 和本机短名解析 |
| PS 能启动 PL，局域网还没分配地址 | 在 PYNQ 用 `sudo bash platform.sh run 'ip -4 addr'` 查看私网和局域网。私网模式仅提供 PS 与 PL 的管理链路，独立模式不启用 PS 磁盘和网络 |
| `df` 中出现两个相同容量的持久目录 | `/root` 绑定自 `/persist/root`，共用一块盘。若 `mountpoint /persist` 或 `mountpoint /root` 失败，先停止写入并检查 PS 端服务 |
| 内存数字比 768 MiB 略小 | Linux 会预留固件、内核和页表空间。用 `free` 看普通内存，`mcbuf status` 看另计的共享池。申请大块普通内存无需更换分配接口 |
| 登录后找不到编译器 | 先看 `/persist/morecore-native-cxx-14.3.0-pgo/bin/gcc` 是否存在。若已安装，按本页设置环境变量。仅运行包不含编译器 |

## 现有安装、升级与回退

**不要对已有安装执行首次安装步骤。** 将新运行包解压到新目录，先运行 `bash platform.sh verify` 和 `sudo bash platform.sh build`。后者只构建 PS 程序。保存 PL 工作并退出所有计算客户端与 SSH。通过 `sudo cat /run/morecore-platform/owner` 查看当前管理目录。在该目录运行下列命令，必须逐条成功。

```sh
sudo bash platform.sh stop
test ! -e /sys/module/mcps
sudo bash platform.sh fsck
```

停机失败时保留映射，先解决占用或报错。严禁强制复位、覆盖活跃位流、直接挂载运行中的镜像。停机后可备份 `/var/lib/morecore/pl-data.ext4`，它含 PL 的 SSH 主机私钥，需私密保存。新旧位流摘要相同且硬件已加载时，进入目标版本目录执行 `sudo bash platform.sh start 64 lan 512`。否则先确认 FPGA 可替换，再用 `boot`。回退时重复正常停机、检查和旧目录启动，保留两版目录、持久盘与公钥。已有 `platform` 或 `current` 链接可能指向历史系统，以 owner 记录为准。

## 在 PL 上编译

日常开发可以使用 PGO 版。需要 `-mtune=morecore` 或 `-mcpu=morecore` 时选 tune 版。两个独立版本都使用 RV32 静态链接和 ilp32d。PGO 版的 C 前端未包含 GCC 静态分析器。已安装 PGO 开发包时，下面的命令会新建临时目录，在 PL 上编译和运行一个 C 程序。应依次看到 `riscv32-linux-musl` 和 `PL_C_42`。

```sh
export MC_KIT=/persist/morecore-native-cxx-14.3.0-pgo
export PATH="$MC_KIT/bin:$PATH"
(
    set -eu
    gcc -dumpmachine
    work=$(mktemp -d /tmp/mc-hello.XXXXXXXX)
    cd "$work"
    printf '%s\n' '#include <stdio.h>' 'int main(void){puts("PL_C_42");return 0;}' > test.c
    gcc -O2 -static test.c -o test
    ./test
    rm test.c test
    cd /
    rmdir "$work"
)
```

新装时，先检查 `df -h /persist`。在工作站进入 `native/`，用 `scp -O morecore-native-cxx-14.3.0-pgo.tar.gz root@morecore.local:/persist/` 和 `scp -O install-kit.sh root@morecore.local:/tmp/` 上传文件。再在 PL 执行 `sh /tmp/install-kit.sh /persist/morecore-native-cxx-14.3.0-pgo.tar.gz`。上传后还需 224 MiB 空间，已有同名目录会拒绝安装。可按需将 `activate.sh` 放到 PL 的 `/root/.morecore-env`，用 `. /root/.morecore-env` 启用开发环境。已启用登录配置的机器可直接使用 `gcc`。SSH 远程单条命令可能不读取登录配置，可用 `ssh root@morecore.local '. /root/.morecore-env && gcc -dumpmachine'`。

本版 Lua 全量构建使用 `-O2 -j3`。编译器和工作副本都放在临时内存盘，源文件保留在持久盘。首次使用其他项目时，建议先比较 `-j2`、`-j3` 和 `-j4` 的整次耗时及最低可用内存。完整编译、缓存、调优和离线复建见验收附件的 `examples/board-build/README.md`。

## 版本边界

1.0.0 在挂载 SD 前优先读取 **已同步的** PS 时间，之后计时与调度由 PL 自己维护。正常授时路径跳过 RTC 读写。PS 未同步时检查 `mcclock` 的 Source 行及 `/run/mc-unsynced`，可在 PS 同步后手动运行 `mcclock sync`。独立模式没有 PS 外设服务。电池断电保持未验，SD 和 eMMC 不能同时使用，本版保留 SD。分段压力实测不涵盖长期运行。

本次 1.0 记录在独立附件中。运行包中标有 rc1 或 0.1.0 的历史成绩只供对照。冻结包中 `docs/PORTING.md` 的硬件示例沿用旧名 hp26n，实际位流以 `implementation.json` 和匹配的 `hardware-snapshot/` 为准。复建软件需要配套交叉工具链，复建 FPGA 工程另需 Vivado、厂商 MIG 和 IP。未附个人数据、主机密钥或账户密码。
