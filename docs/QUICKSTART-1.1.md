# MoreCore OS 1.1.0 · AC880 Pro

适用于 AC850-CORE 与 AC880-CB 的匹配组合，位流为 `hp26yz2`。PL 的 26 个 RV32IMAFD 核独立运行 Linux、编译器和应用。ARM 上的 PYNQ 管理启动，提供 SD 块设备、扩展内存、网络和启动授时。运行包不含用户磁盘或登录密钥。

## 已经部署好

在同一局域网使用 `ssh root@morecore.local` 或 `ssh root@morecore`。首次连接请先从 PYNQ 终端运行本版 `sudo bash platform.sh status` 核对主机指纹。若名称解析不可用，可从该输出查找 PL 的 DHCP 地址。

```sh
neofetch
mcclock
mcbuf status
df -h / /persist /root /run /tmp /dev/shm
```

| 使用场景 | 数据放置 |
| --- | --- |
| 配置、安装程序、源代码和工作成果 | 直接放在 `/etc`、`/usr/local`、`/opt`、`/var/lib`、`/home`、`/root` 等常规路径，支持修改、删除和重命名。需跨重启的临时文件可放在 `/var/tmp` |
| 从 1.0 迁入的数据、编译器和主目录 | 路径仍为 `/persist` 和 `/root`，与 `/` 使用同一份 ext4 空间，三个容量不能相加 |
| 临时编译文件与共享内存 | `/tmp` 和 `/dev/shm` 各自上限 32 MiB，重启清空。较大的构建放在持久目录，或自行挂载合适大小的临时内存盘并在停机前卸载 |
| 本次启动状态 | `/run` 上限 8 MiB，`/var/run` 指向它。`/dev`、`/proc` 和 `/sys` 随内核重建 |

PS 控制台和 Notebook 的命令历史只写到 `/run/mc-console.history`，随重启清空。交互式 SSH 仍使用用户自己的 `~/.ash_history`。BusyBox 对命令历史有条数限制，需要长期保留的命令请写成脚本。

基础系统放在 RAM，OverlayFS 把改动写入 ext4。修改过的文件会覆盖以后镜像的同名文件，删除记录也会保留。慎改 `/bin`、`/sbin` 和启动脚本。默认 DNS 文件是指向 `/run/resolv.conf` 的符号链接，由 DHCP 更新。需要固定 DNS 时用普通文件替换这个链接。SSH 登录公钥由 PS 在开机时下发。独立模式 `local` 与 `local-morecore` 没有 PS 块设备，使用易失内存根。

## 准备运行包

在电脑核对可信的外部 SHA-256。完整包解压后用 `sha256sum -c SHA256SUMS` 或 PowerShell 的 `./Verify.ps1` 校验。上传 `morecore-os-1_1_0-ac880-pro.zip` 到 PYNQ 用户主目录。保留旧版目录、Notebook 和所有链接。**如果目标目录已存在，先核对版本，勿混合解压。**

```sh
mkdir -p ~/morecore
cd ~/morecore
unzip -n ~/morecore-os-1_1_0-ac880-pro.zip
cd morecore-os-1_1_0-ac880-pro
bash platform.sh verify
```

### 从 1.0 升级

1. 在新目录执行 `sudo bash platform.sh build` 和 `sudo bash platform.sh storage-plan auto`。前者编译 PS 工具，后者只估算容量。使用 `sudo cat /run/morecore-platform/owner` 核对运行版本。**不要对旧系统重复执行 setup。**
2. 在 PL 保存工作，导出旧版 RAM 根下的重要修改。旧盘只含原来的 `/persist` 和 `/root`。退出所有 PL SSH 会话，关闭后台应用和共享计算客户端。
3. 在 PYNQ **当前运行的 1.0 目录**执行下列命令，每一步成功后再继续。已经停机时仅做离线检查。

```sh
sudo bash platform.sh stop
test ! -e /sys/module/mcps
sudo bash platform.sh fsck
sudo bash platform.sh storage-info
```

4. 确认没有活动服务或 loop 挂载。将实际的 `pl-data.ext4`、PS 的 `/var/lib/morecore/authorized_keys` 和已有的 `lan.mac`、`storage.json` 备份到另一台受保护的电脑，离线核对 SHA-256。磁盘内含 PL 的 SSH 主机私钥。不要上传备份或将其混入发布包。
5. 回到 **1.1 目录**，只在第一次升级时执行迁移。

```sh
cd ~/morecore/morecore-os-1_1_0-ac880-pro
sudo bash platform.sh storage-plan auto
sudo bash platform.sh storage-migrate auto
sudo bash platform.sh fsck
sudo bash platform.sh storage-info
```

迁移先校验只读原盘，复制并回读比对，再对副本扩容、分配新 UUID 和调整目录结构。完成检查后才发布独立的 `pl-system.ext4`。若已存在同名目标、旧盘异常或空间不足会停止。不要通过改名、删除旧盘或强制格式化绕过检查。意外中断后保留所有镜像，检查是否有正在使用的临时文件和已发布目标。

`auto` 按目标所在文件系统普通用户可用空间计算，保留至少 3 GiB 或文件系统容量的 20%，取较大者，并留出 64 MiB 余量。通常按 512 MiB 步长预分配，自动新建上限 4 GiB，迁移不缩小旧盘。可以用整数 MiB 代替两处 `auto`，例如 `1536`。预分配后 PL 写满自己的盘不会继续按文件大小挤占 PS 空间。PS 的其他应用仍可消耗剩余空间。

### 全新板卡

确认硬件和 PYNQ 内核构建目录匹配，传入自己的 Ed25519 **公钥**。在已校验的 1.1 目录执行以下命令。已有 1.1 盘和公钥时只需 `build` 和 `storage-info`。

```sh
sudo bash platform.sh storage-plan auto
sudo bash platform.sh setup ~/workstation.pub auto
```

## 启动与停止

已有空闲的同版位流时，在 1.1 目录执行 `sudo bash platform.sh start 64 lan 512`。PS 刚上电或需要重载位流时，确认 FPGA 可以替换后用 `sudo bash platform.sh boot 64 lan 512`。两条命令只选一条。用 `sudo bash platform.sh status` 核对版本、时钟、挂载和网络，登录后检查旧文件。PS 的开机配置保持原样。

完整包内的 `MoreCore-OS-1.1.ipynb` 绑定到版本目录和清单摘要。将其放在 PYNQ Notebook 目录，默认从 `/home/xilinx/morecore` 加载对应版本，可在运行首个单元前设置 `MC_RELEASE_ROOT` 指向该版本目录的上级绝对路径。系统在线时用 `mc.storage()`、`mc.memory()` 和 `mc.run("df -h /")`。仅在 PL 停止且位流已加载时运行以下启动命令。冷启动还需指定 `replace=True`。

```python
mc.boot(shared_mib=64, ram_mib=512, lan=True, tick=25)
```

满配需要 PS 启动前有超过 704 MiB 可用内存。连续池 64 MiB 会使可用 CMA 很少，PS 还有 DMA 任务时可用 32 MiB 池。PS 普通内存也紧张时可用 `32 lan 192`。内存参数独立于磁盘容量。

停机前保存工作，关闭 PL 应用和 SSH，卸载额外挂载点。回到当前运行目录执行 `sudo bash platform.sh stop`，确认 `/sys/module/mcps` 已消失，再执行 `sudo bash platform.sh fsck`。停机失败先查占用，保留 PS 服务。出现恢复控制台时先诊断挂载和文件系统，避免写入易失根。**不要直接复位或断电，不要在 PL 在线时挂载、修复或复制后端镜像。**

回退时先正常停止 1.1 并备份新盘，然后进入保留的 1.0 目录启动。**两版磁盘在迁移后独立演进，没有自动合并。** 切换前先导出后续需要的文件。板载 SD 与 eMMC 共用同一通道，这套安装保留 PYNQ 的 SD 启动方式。

## 原生开发与源码

已迁移开发包时直接用 `. /root/.morecore-env`、`gcc -dumpmachine`。首次安装可从完整包的 `native/` 上传 PGO 版 `.tar.gz` 到 PL 的 `/persist/`，把 `install-kit.sh` 传到 `/tmp/`。使用传统 SCP 时加 `-O`。确认除压缩包外另有 224 MiB 余量后，在 PL 运行以下命令。

```sh
sh /tmp/install-kit.sh /persist/morecore-native-cxx-14.3.0-pgo.tar.gz
export PATH=/persist/morecore-native-cxx-14.3.0-pgo/bin:$PATH
gcc -dumpmachine
```

完整包另含可选 tune 编译器、两套原生开发包源码、`src-morecore-os-1_1_0-ac880-pro.zip` 和实测记录。用浏览器打开包内的 `hp26yz2-1.1.html` 可以离线逐轮查看。运行包内的 `docs/PLATFORM.md` 说明控制与恢复，源码包的 `docs/PORTING.md` 说明离线重建、QEMU 验证与更换板型。软件复建需兼容的交叉工具链，重新综合还需要厂商 IP、MIG 和 Vivado。
