# MoreCore OS 1.1 · 存储与整机复核

本版在原来的 AC880 Pro、hp26yz2 位流和 26 核 RV32IMAFD 上更换根文件系统。验收分别覆盖升级前的旧盘、隔离测试盘和正式运行包。操作步骤见[安装与迁移](QUICKSTART-1.1.md)。完整交付的 `验收记录.md` 给出实测值。历史成绩按原测试文件系统保留。

## 复算结果

在项目仓库用 Python 3.10 或更新版本运行以下命令。复算只读公开数据，无需连接开发板。完整包内的 `hp26yz2-1.1.html` 展示六轮存储对照、三轮原生编译和每次重启的用时。附加 `--html report.html` 可生成一份新的离线图表。

```sh
python3 -B scripts/replay_110.py
python3 -B sim/storage_results_test.py
```

从完整交付验证时，把运行 ZIP 和源码 ZIP 解压到同一上级目录，保留 `measurements.json`。进入解压出的源码目录，指定交付数据。运行包内的清单也可单独核对。

```sh
python3 -B scripts/replay_110.py ../measurements.json --runtime ../morecore-os-1_1_0-ac880-pro
(cd ../morecore-os-1_1_0-ac880-pro && sha256sum --quiet -c SHA256SUMS)
```

`baseline` 和 `current` 每行依次为启动 64 个进程的用时、原生 GCC 编译小程序的用时、持久目录写入和回读速度。时间单位为百分之一秒，速度单位为百分之一 MiB/s。`paired` 每行依次为持久目录写、读和根目录写、读，速度单位相同。`native_us` 记录每轮全量、改单文件和无改动构建时间。`stages_us` 记录各阶段逐轮耗时。后两项单位均为微秒。数据文件绑定运行包清单和位流，公开数据不包含私有原始日志。复算无法代替在板测试。

## 分层检查

| 场景 | 检查方法与通过条件 |
| --- | --- |
| 旧版升级 | 停止旧版并备份，核验原盘、副本摘要和新盘目录树，保留原盘、公钥、LAN 身份与旧目录。离线再次核验旧盘字节一致。在全部测试结束时，在 PL 上核验原有文件内容、目录、链接、权限和属主 |
| 控制台历史 | 隔离测试盘预置 SSH 历史，跨重启检查 PS 控制台只在 /run 写历史，原样保留 SSH 历史 |
| 错误和中断 | 用临时镜像模拟卷标不符、空间不足、文件锁、链接、迁移中断和目标冲突。不得覆盖已有盘。错误布局必须进入恢复控制台，不能报告就绪 |
| 多内核 | 在隔离盘间切换定制 25 Hz、定制 100 Hz 和原版加驱动，检查配置、可执行位、链接、重命名和删除。原版与定制独立启动仅使用 PL 本地内存 |
| 写满 | 仅用独立小容量测试盘，保留重要样本后写至 ENOSPC。正常停机检查，重启核对样本，移除填充文件后再次写入 |
| 中断恢复 | 只在模拟器中中止已执行 sync 的 PL，保留宿主与其缓存，重启检查 ext4 日志回放和内容。硬件突然掉电不在该测试范围内 |
| 实板启动 | 使用满配 64 MiB 连续池和 512 MiB 普通扩展，检查时钟、SSH 身份和主机名、内存分层、硬件中断、网络、共享池、矩阵和两种磁盘路径 |
| 重启 | 4 组，每组 5 次。每次正常停止，检查归还内存、只读文件系统检查、不同启动标识、同一 SSH 身份和授时先于挂载。核对 7 个持久路径及 3 个易失路径，另验 /persist 随机样本 |
| 压力 | 独立的计算、内存与存储、网络三段各累计至少 600 秒。网络段并行跑私网和局域网，正常结束后再运行下一项 |
| 应用 | 三次全量构建 Lua 5.4.8，编译器从 /persist 运行，工作目录使用 /opt 下的新目录。固定 PGO GCC 14.3.0、-O2、-j3、大文件优先，不启用编译缓存。全量中位不超过 30 分钟，改单文件中位不超过 60 秒。校验程序并跨重启执行 |

实板的存储对照依次交替运行 `mcio root 8` 与 `mcio disk 8` 共六组。每个命令创建独有临时文件，打开后取消目录项，直接写入 8 MiB，执行 fdatasync 后直接回读校验。PS 文件页缓存启用，读数不能用于推导裸 SD 持续速度。PL 的临时编译目录和编译器位置会影响速度，尤其不能混用 1.0 的内存盘成绩。

## 重跑

在独立开发用 Linux 上执行存储测试和[离线重建](PORTING.md)。真实 loop 测试需要特权和私有挂载命名空间。QEMU 在独立网络命名空间中运行。不要在用户盘上做写满或异常中止测试。

```sh
sudo unshare --mount --propagation private -- python3 -B sim/storage_test.py
python3 -B sim/shortcheck_pause.py
JOBS=4 python3 -B scripts/platform_replay.py ../morecore-os-1_1_0-ac880-pro --rebuild "$HOME/mc-11-check" --qemu
```

实板测试从已安装、空闲且备份完成的系统开始。启动命令和 `oscheck.py --large --io --require-fabric` 见[板端指南](PLATFORM.md)。用 PYNQ Python 运行 `shortcheck.py --status` 记录当前身份。依次在 PL 运行 `sh pl-stress.sh compute` 和 `sh pl-stress.sh memory`。PYNQ 的 `shortcheck.py --network` 与电脑的 `LinkStress.ps1` 配对。先关闭 PL 会话，再单独运行 `shortcheck.py --restart-group 1` 至 `4`。脚本支持在轮次间通过 `--stop-file` 暂停，应等待当前启动或停止流程结束。不要强制复位。应用测试参考源码中的 `examples/board-build/README.md`。

用 `scripts/pl_stress_results.py RUNTIME --directory LOGS/short --complete` 核对原始阶段和重启日志。维护者在保管原始数据的电脑上运行 `scripts/replay_110.py NEW.json --capture RUNTIME LOGS` 导出新的公开结果。该操作拒绝覆盖现有结果。先用原始日志复核，再用 `python3 -B scripts/pack_110.py release --results NEW.json` 生成完整包，给出 `--out` 可另选空目录。打包程序核对运行与源码两个 ZIP 的内部清单、四个原生归档和绑定 Notebook，用户镜像与会话记录始终留在本地。
