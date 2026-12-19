# 在 PL 本机做手写数字检索

使用 Optdigits 训练集 3,823 个样本作为图库。对 1,797 个查询各自计算 64 维平方距离，平局取最小的图库编号。独立参考程序在准备数据时生成正确答案。运行时在得到结果后才拿它验证每个编号和距离。程序同时报告分类正确率。全部计算和合并由同一 PL 的 RV32 进程及线程完成。

先在工作站运行 `python3 examples/digit-search/prepare.py --source optdigits.arff --out digits`。省略 `--source` 时脚本从 OpenML 下载并校验输入。把 `digits.dat`、`expected.dat`、`knn.c` 和 `tile.h` 放在 PL 的同一目录内。已在 PL 上配置原生开发包和 PATH 时可以这样复现。

```sh
gcc -O3 -fomit-frame-pointer -static -pthread -DMC_CHUNK=7 knn.c -o knn
MC_PIN=1 ./knn query 16 1797 5
./knn tile 1 1 100
./knn tile 8 1797 5
./knn tile 13 1797 5
./knn tile 26 1797 5
wall all-8 ./knn tile 8 1797 1
```

`query` 按查询分工，每个线程直接产生自己负责的最近邻。`tile` 按图库分工并合并局部结果。`MC_PIN=1` 限制工作线程只绑定到当前进程许可的核。`MC_CHUNK` 控制分块，建议保留不同板型的对照。

1.0.0 在 hp26yz2 上的实测使用 GCC 14.3.0、`-O3 -mtune=morecore -static -pthread -DMC_CHUNK=7` 和 `MC_PIN=1`。整批用 `query 16 1797 5`，单批中位耗时 343.279 毫秒。已加载模型的逐条请求用 `tile 8 1 100`，中位耗时 11.822 毫秒，P95 为 14.714 毫秒。单次启动还需计入读取数据和创建线程。复现时需用带 MoreCore 后端的 tune 版。上面省略调优参数的命令也可使用 PGO 版，结果要分开比较。[早期候选版本的结果](../../docs/QUALIFICATION.md#手写数字检索)单列。

在 AC880 Pro 的 hp26n 上，显式设为 7、启用绑定时，整批 1,797 条查询的中位用时如下。该数据用于挑选复测参数，新位流需要重新测量。

| 线程 | 1 | 8 | 13 | 16 | 20 | 26 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| tile，毫秒 | 4998.5 | 717.9 | 599.6 | 622.2 | 636.5 | 724.7 |
| query，毫秒 | 4997.2 | 671.9 | 424.6 | 381.6 | 440.9 | 509.2 |

一次一条时，`tile` 单线程的中位用时为 16.924 毫秒，P95 为 18.55 毫秒。使用 26 线程时 P95 为 59.02 毫秒。用 `MC_PIN=1 sh pl-search.sh ./knn wall >search.log` 复测，随后在工作站运行 `python3 scripts/pl_search_results.py search.log` 检查结果和时序。

每条 SEARCH 计入本轮查询打包、搜索和全局最小值合并。MODEL 是读取训练数据、构造索引和创建线程的耗时。最后一条命令包含进程创建、文件读入、验证和退出，适合比较一次性运行的总时间。可用第四个参数重复查询已加载的模型。1,797 个距离和编号都必须匹配，分类命中 1,761 个。输入限于 0–16，以保证单次 32 位乘法打包两项时低位不会进位。生产环境中应为新数据重新检查此条件。

## 多个客户端各发一条请求

将 `interactive.c` 和 `pl-clients.sh` 放到已经准备好两个数据文件的目录中。在 26 核 PL 内执行下列命令。若使用 tune 工具链，可在编译选项中加 `-mtune=morecore`。

```sh
gcc -O3 -std=c11 -fomit-frame-pointer -static -pthread interactive.c -o interactive
strip interactive
sh pl-clients.sh >clients.log
```

每个客户端由一个线程模拟，循环中一次只保留一条在途请求。读共享图库，依次测量 1、4、8、13、26 个客户端，然后倒序复测。每组处理全套 1,797 条查询，输出每条请求起止时刻及最近邻结果。延迟包含 PL 计算和调度，网络、排队到达和模型装载另计。将当次程序和日志取回工作站，执行 `python3 -B scripts/pl_clients_results.py clients.log --binary interactive --csv clients.csv` 检查重叠区间、每条距离与编号并导出数据。可以直接用 `python3 -B scripts/pl_clients_results.py clients.csv` 复算。
