# MoreCore OS 的 PL 原生编译环境

开发包在 RV32 Linux 内运行 GCC 14.3.0、GNU binutils 2.44、GNU Make 4.4.1 和 ccache 3.7.12。目标为 `rv32imafd_zicsr_zifencei`、`ilp32d`，使用 musl 1.2.5、静态链接，指令宽度为 32 位。C++ 包还包含 g++ 和 libstdc++。工具链不启动远程任务，不需要 PS 运行编译器，也不需要 Python、网络或额外的常驻服务。开发包解压后可以整体移动。

## 在 PL 上使用

1.1 沿用 1.0 的 `-pgo` 和 `-tune` 两套原生工具。日常开发优先选 PGO。需要 `-mtune=morecore` 时选 tune。先核对发布包和工具链摘要，再将对应的压缩包复制到 PL 的 `/persist/`，将同一版的 `examples/board-build/install-kit.sh` 复制到 `/tmp/`。安装前至少保留 224 MiB 空闲空间。脚本会拒绝已有安装，成功后可以自行移走压缩包释放空间。从 1.0 迁移后已有的编译器可照常使用。

```sh
kit=/persist/morecore-native-cxx-14.3.0-pgo
sh /tmp/install-kit.sh "$kit.tar.gz"
export PATH="$kit/bin:$PATH"
gcc -dumpmachine
mc-smoke "$kit" /tmp/check-native
```

再次登录只需设置 `kit` 和 `PATH`。验收附件提供 `activate.sh`，可复制到 PL 的 `/root/.morecore-env`，在当前 shell 运行 `. /root/.morecore-env` 启用 PGO 工具链并设置 `MC_KIT`。脚本可以重复载入。示例把构建产物放在临时内存盘，重要源文件请保存在 `/root` 或 `/persist`。不要在 PL 运行时从 ARM 挂载这块盘。

若需手动解压，将压缩包和配套摘要复制到已挂载的持久盘。先用可信的摘要核对文件。下面在新目录解压 PGO 包。解压后的程序和源文件都占用空间，请先检查 `df -h`。本地启动时也可以把开发包放在足够大的本地文件系统中。

```sh
uname -m
cd /persist
name=morecore-native-cxx-14.3.0-pgo
sha256sum -c "$name.tar.gz.sha256" || exit 1
dest=$(mktemp -d "$PWD/native.XXXXXXXX") || exit 1
tar -xzf "$name.tar.gz" -C "$dest" || exit 1
kit="$dest/$name"
(cd "$kit" && sha256sum -c SHA256SUMS >/dev/null)
export PATH="$kit/bin:$PATH"
gcc -dumpmachine
gcc -O2 -static -pthread demo.c -o demo
./demo
```

一次性自测可运行 `mc-smoke "$kit" /tmp/mc-test`，最后一个参数指定不存在的目录。它用 GNU Make 编译含线程的 C 程序，有 g++ 时再编译一个 STL 程序。随后清空目标文件，复编、比较两次哈希，检查 ELF 和 ABI，在 PL 上运行。输出应包括 `C 42`，C++ 包还应输出 `C++ 42`。

有 Makefile 的项目可以执行 `mc-make -j4`。未指定并行度时使用 `MC_JOBS`，默认 2。缓存默认放在 `$HOME/.cache/morecore/<工具链摘要>`，上限由 `MC_CACHE_SIZE` 设置，默认 64M。用 `MC_CACHE_DIR` 指定专用目录，或用 `MC_CACHE=0 mc-make` 绕开缓存。使用标准 `make` 也可以。链接时显式传入 `-static`。工具链没有启用 LTO。

## 完整编译测量

在 PL 上把未经编译的 Lua 5.4.8 源码解压至独立的可写目录。以下命令修改该副本的 lbaselib.c 并删除其构建产物，每次缓存测试需要新的副本。

```sh
pl-lua.sh "$kit" 4 O2 order off /tmp/first/lua-5.4.8/src
pl-lua.sh "$kit" 4 O2 order cold /tmp/second/lua-5.4.8/src
```

脚本要求 RV32 Linux，清除交叉工具变量，并从指定开发包选择编译器、汇编器、链接器、归档器和 Make。首次编译 34 个 C 文件，生成静态库、lua 和 luac。计时覆盖 Make 及所有子任务。清理源码副本、核验和运行输出程序分别在计时区间外完成。脚本同时验证真实编辑后重编一个文件并重新链接两个程序，以及无改动时的 Make 开销。

`base` 保持原 Makefile 顺序，`order` 让较大文件优先，`pipe` 传递 `-pipe`，`fast` 组合后二者。名字不保证提速。缓存未命中、缓存命中、真实单文件修改和无改动检查各自独立报告。`-O2` 同时校验两个程序的 SHA-256。可单独测量 `O0` 或 `Og` 的开发构建，不能将它们等同于优化构建。工作目录、可用内存、缺页、上下文切换与编译耗时一起记录。

在 26 核 PL 上连续跑三轮关闭缓存的验收，可以执行下列命令。目录必须尚不存在，原始源码包只读。每轮都解压一份全新源码，并保留编译命令、日志和成品。测试需要约 20 MiB 额外空间，建议全程使用同一个文件系统。这里的冷编译指清除目标文件并关闭编译器缓存，Linux 仍可复用普通文件页缓存。

```sh
sh pl-series.sh "$kit" lua-5.4.8.tar.gz /tmp/lua-results 3 3 order > series.log
```

在包含验收脚本的源码目录内运行 `python3 scripts/pl_build_results.py series.log`。该工具逐轮核对哈希、命令数量、串行编辑和运行结果，再分别输出全量、修改和无改动耗时的中位数。单轮结果可用于筛选配置，正式验收还需核对同一实板、位流、内核及其他条件。

1.1 可直接在持久根目录下构建。将上例的 `/tmp/lua-results` 换成未创建的 `/opt/lua-results`，将 `kit` 指向 `/persist/morecore-native-cxx-14.3.0-pgo`。工作副本、目标文件和日志会随重启保留。验收脚本区分 `overlay`、`/dev/mcd0` 和 `tmpfs`，不要把不同文件系统的结果混合求中位数。

需要把三轮分开进行时，用 `sh pl-series.sh "$kit" "$src" "$dest" 3 1 order` 每次运行一轮，分别保存三个日志，使用相同的工具、工作文件系统、核数和内存设置。每轮使用未创建过的 `dest`。每次启动都在 PYNQ 保存一次 `shortcheck.py --status` 的输出。若三轮共用一次启动，在工作站运行 `python3 -B scripts/pl_build_results.py --accept "$runtime" --kit "$native" --status boot.log first.log second.log third.log`，其中 `runtime` 和 `native` 分别指向解压后的系统包和原生开发包。多次启动时逐一追加 `--status` 和对应的文件名。工作站会核对五个工具的摘要、唯一运行编号、时钟、调度开关、内存与文件系统。中途退出只需重跑未完成的那一轮。

1.0.0 实测时在 512 MiB 普通扩展、64 MiB 共享池的空闲 PL 上创建了一个 384 MiB 的 tmpfs。三轮都从这个临时目录使用编译器和新建工作副本。持久盘中已安装的 PGO 编译器保持不变。若需复现，可将配套源码归档 `src-morecore-native-14.3.0-pgo` 里的 `inputs/lua-5.4.8.tar.gz` 和验收附件里的 `pl-series.sh` 复制到 PL 的新目录，在该目录执行以下命令。临时盘的容量上限按使用量分配。请先检查 `free` 和 `mcbuf status`，并确认当前没有其他负载。

```sh
(
    set -eu
    set -C
    ram=$(mktemp -d /tmp/mc-lua.XXXXXXXX)
    echo "Temporary mount $ram"
    mount -t tmpfs -o size=384m,mode=0700 tmpfs "$ram"
    name=morecore-native-cxx-14.3.0-pgo
    cp -a "/persist/$name" "$ram/"
    (cd "$ram/$name" && sha256sum -c SHA256SUMS > "$ram/verified")
    for i in 1 2 3; do
        sh pl-series.sh "$ram/$name" lua-5.4.8.tar.gz "$ram/run-$i" 3 1 order > "round-$i.log"
    done
)
```

三个 `round-*.log` 写在执行命令的原目录中。临时盘上的 Make 日志、源码副本和输出程序随卸载消失。先按需备份，再确认构建已退出，使用开头打印的实际路径执行 `umount /tmp/mc-lua.XXXXXXXX`，最后用 `rmdir` 删除已空的目录。中途退出也需要执行这两步。

## 可选的 PGO 版本

名字带 `-pgo` 的独立开发包使用项目 C 源码训练过的 RV32 GCC C 前端。训练不使用 Lua，实际开发时所有编译和链接仍在 PL 上完成。该版本的 C 前端未启用 GCC 静态分析器，需要 `-fanalyzer` 时请使用常规包。两种版本拥有不同的缓存目录，可以并列解压。C++ 前端和目标指令集保持不变。

在配套的 `src-morecore-native-14.3.0-pgo` 源码目录内，执行 `JOBS=3 bash examples/board-build/native-build.sh ./inputs "$HOME/mc-native-pgo" pgo`。源码包附带校验清单和 `profiles-pl/` 训练计数，复建时默认读取这份固定输入。`sw/` 是生成训练数据的输入快照，包含 9 个 C 文件及其头文件。若希望重新训练，在工作站安装提供 `qemu-riscv32` 的 qemu-user，设置 `MC_RETRAIN=1` 并另选新目录。重新训练时观测到的计数可能不同，需重新记录编译器摘要并复测。

## MoreCore 目标后端

名字带 `-tune` 的独立 C/C++ 开发包在 GCC 14.3.0 的 RISC-V 后端中加入了 MoreCore 流水线、指令选择和成本模型。默认选项保持 `rocket`。在 PL 上执行以下命令，`kit` 指向解压出的调优版开发包。

```sh
export PATH="$kit/bin:$PATH"
mc-tune-test "$kit" /tmp/backend-check
gcc -O2 -mtune=morecore -static -pthread demo.c -o demo
g++ -O2 -mcpu=morecore -static demo.cpp -o demo-cxx
```

对速度敏感的程序还可以试 `-O3 -mtune=morecore -falign-functions=32`。在 hp26yz2 的六轮配对测试中，Lua、矩阵和数字检索三个完整进程相对同级 Rocket 分别节省 2.47%、2.75% 和 2.06% 的时间。该选项会增加代码大小，`-O2` 的 Lua 只得到 0.01% 的配对降幅。对照时设置 `MC_TUNE_ALIGN=32` 再运行 `compare-tune.sh`，仅对 MoreCore 组加对齐选项。省略该变量时只比较 `-mtune`。请连同 `flags.txt`、`sizes.txt` 和编译器摘要一起保留测试结果。

`-mtune=morecore` 仅选择微架构。使用 `-mcpu=morecore` 时默认使用 `rv32imafd_zicsr_zifencei`，本开发包的 ABI 为 `ilp32d`。不需要自定义指令，也不启用快速浮点近似。对外发布时可用 `-mtune=rocket` 做同一编译器的对照。测试程序把两个调优目标的对象静态链接，并校验 8,448 对输入、浮点参数、线程和原子操作。

* 普通整数运算单发射。加载、移位和乘法可以每拍接收一条独立指令，依赖它们的消费者需要间隔两条独立指令才能隐藏等待。32 位左移一位可以走整数加法旁路。
* 同时需要整数商和余数时，可用一次除法和局部乘减。共享除法器的等待时间与操作数和竞争有关。浮点代价参考 `sim/tune.S` 的热循环，其他核休眠。调度器的成本数字不能替代多核墙钟实测。
* 在 `src-morecore-native-14.3.0-tune` 根目录执行 `JOBS=3 bash examples/board-build/native-build.sh ./inputs "$HOME/mc-native-tune" tune`。补丁为 `examples/board-build/gcc-14.3.0-morecore.patch`，基于 GCC 14.3.0，按 GPL-3.0-or-later 提供。未修改的库、标准包和 PGO 版可以继续并行使用。
* 在项目开发树中可用 `compare-tune.sh` 准备相同源代码的 O2 和 O3 对照。设置 `CROSS_COMPILE` 为带路径的交叉工具前缀，`MC_GCC_PREFIX` 可指向已打补丁的 GCC 构建目录中包含 `cc1` 的目录。依次传入 Lua 源码包、Optdigits 数据目录和新输出目录。解压 `guest.tgz` 后在 PL 中运行 `sh pl-tune.sh`，用 `scripts/pl_tune_results.py` 审核六组交替实验的完整进程用时。交叉生成这些程序所用的时间不计入 PL 原生编译成绩。

## 构建和来源

配套源码包保留相同的目录结构。进入解压后的根目录，在 Linux 的大小写敏感文件系统中运行以下命令。工作目录需要尚不存在。构建机需要 GNU 构建工具、C/C++ 编译器、GNU Make、binutils、Autoconf、gperf 3.1、Perl、gawk、bison、flex、rsync、tar、gzip 和 xz。Ubuntu 22.04 上建议使用无空格路径。

```sh
JOBS=3 bash examples/board-build/native-build.sh ./inputs "$HOME/mc-native-rebuild"
```

`inputs.sha256` 固定所有归档。引导步骤先生成构建机上可运行的工具，再用它构建 PL 程序。PL 开发包只保留 RV32 可执行文件、脚本、库、头文件和许可证。`native-pack.sh` 可以从已构建的工作目录重新分装，第三个参数为 `c` 或 `cxx`。源码输入包括 musl-cross-make 的 33ed1915d66485ac9a5efd5995410bca6cd8ff26 版本、GNU 上游源码、musl、Linux 6.6.76 用户态头文件来源、ccache 的 v3.7.12 源码和 Lua 5.4.8。config.sub 来自构建机的 GNU config，日期为 2022-01-03。各组件按其随附许可分发，见 LICENSES 和配套源码。

`profile-pl.sh` 是可选的编译器训练实验，使用项目自身的 C 源码和本机 QEMU，独立于标准包。开发树的 `comparison/` 仅保留历史对照实验，不进入 PL 开发包或开机流程。
