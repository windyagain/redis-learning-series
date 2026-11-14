# 第 02 集实验：500 个独立键 vs 5 个 Hash

学习目标：看懂同样的数据，独立 String 键和 Hash 为什么占用的内存不同，并会用 `MEMORY USAGE … SAMPLES 0` 和 `INFO memory` 自己量。

## 复现

```bash
bash lab/run-lab.sh 3 > lab/results/run-1.txt
```

脚本每个场景都启动一个全新的临时 Redis：只绑定 `127.0.0.1:6402`（可用 `LAB_PORT` 改），`--save "" --appendonly no`，数据目录是 `mktemp -d`，测完 `shutdown nosave` 并删除目录。不连接任何已有实例。端口被占用时直接退出。

## 环境（2026-11-14 实测）

| 项 | 值 |
| --- | --- |
| Redis | 8.10.1，standalone，Homebrew 版 |
| 系统 | macOS 26.3（Darwin 25.3.0 arm64，Apple M5） |
| mem_allocator | libc |
| hash-max-listpack-entries / value | 512 / 64（本版本默认，未改配置） |
| latency-tracking | yes（默认） |
| 持久化 | 关闭 |

## 数据

- A：`SET badge:u0001 passed` … `badge:u0500`，500 个 String 键，值都是 6 字节的 `passed`。
- B：`HSET badges:g1 u0001 passed` …，5 个 Hash，各 100 个字段。前缀从键名挪到 Hash 键名上，字段名只留编号。
- C：另建 `edge:v64` 和 `edge:v65`，各 100 个字段，只把 `u0100` 的值改成 64 / 65 字节。
- D：`EXPIRE badges:g1 3600`；`HEXPIRE badges:g2 3600 FIELDS 1 u0101`。

## 结果（三轮，各轮单独列出，不取平均）

| 测量 | 第 1 轮 | 第 2 轮 | 第 3 轮 |
| --- | --- | --- | --- |
| A 单键 `MEMORY USAGE … SAMPLES 0` | 48（500 个键最小值和最大值都是 48） | 48 | 48 |
| A 逐键合计 | 24,000 | 24,000 | 24,000 |
| A `used_memory` 写入前后增长 | 31,136 | 30,896 | 31,056 |
| A `OBJECT ENCODING` | embstr | embstr | embstr |
| B 每个 Hash `MEMORY USAGE … SAMPLES 0` | 1,535 ×5 | 1,535 ×5 | 1,535 ×5 |
| B 逐键合计 | 7,675 | 7,675 | 7,675 |
| B `used_memory` 增长 | 7,904 | 7,888 | 7,888 |
| B `OBJECT ENCODING` | listpack | listpack | listpack |
| C `edge:v64` | listpack，1,593 | 同 | 同 |
| C `edge:v65` | hashtable，4,466 | 同 | 同 |
| C `edge:v65` 改回 `passed` 后 | 仍是 hashtable | 同 | 同 |
| D 设字段 TTL 后 `badges:g2` 编码 | listpackex | 同 | 同 |

单位都是字节。原始输出见 `results/run-1.txt`。不要把这里的数字算成“节省比例”套到别的版本、分配器或数据上。

## 测量时踩到的坑

- **两把尺子范围不同。** `MEMORY USAGE` 只估算一个键和它的值；`used_memory` 是整个实例的分配量，还包含主键表的桶数组、客户端缓冲等。A 的实例增长比逐键合计多，主要就差在这些地方。`MEMORY STATS` 里 `overhead.hashtable.main` 在 A 为 20,424、B 为 552，但这个字段和 `MEMORY USAGE` 的统计口径有重叠，不能直接相加。
- **每种命令第一次执行会多分配约 24 KB。** 原因是默认开启的 `latency-tracking`：每种命令首次执行时，Redis 为它分配一份延迟直方图。关掉 `latency-tracking` 后这部分增长消失（本机验证）。不预热时，A 和 B 的“写入前后增长”都会多出约 49 KB，与数据无关。脚本里的 `warm()` 会先把用到的命令各跑一次，再取基线。
- 本机是 libc 分配器；Linux 上默认多为 jemalloc，取整方式不同，字节数会变。

## 过期粒度

独立键可以逐个 `EXPIRE`。对 Hash 用 `EXPIRE` 作用于整个键。字段级过期（`HEXPIRE` 等）从 Redis 7.4 开始提供，更早的版本没有。本实例给一个字段设置 TTL 后，编码从 `listpack` 变为 `listpackex`，内存需要重新测。
