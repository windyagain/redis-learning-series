# 第 03 集实验：调试预览工作台的预览键与设置键

学习目标：分清 Redis 的两种删除。TTL 到期删的是「设了过期且时间已到」的键；达到 `maxmemory` 时，按 `maxmemory-policy` 在候选范围里挑键逐出，这些键的 TTL 可能还很长，也可能根本没有。会用 `INFO stats` 里的 `expired_keys` 和 `evicted_keys` 分辨键是从哪条路没的。

## 复现

```bash
bash lab/run-lab.sh 3 > lab/results/run-1.txt
```

每段实验都启动一个全新的临时 Redis：`--port 0`（不监听任何 TCP 端口），只开 `mktemp -d` 目录下的 Unix socket（权限 700），`--save "" --appendonly no`，`--enable-debug-command local`（只给实验一 A 关主动过期用）。每段结束 `shutdown nosave`，脚本退出时再删除临时目录。不连接任何已有实例。

## 环境（2026-11-14 实测）

| 项 | 值 |
| --- | --- |
| Redis | 8.10.1，standalone，Homebrew 版 |
| 系统 | Darwin 25.3.0 arm64，本机物理内存 34359738368 字节（32 GB） |
| mem_allocator | libc |
| 默认 | maxmemory 0、maxmemory-policy noeviction、maxmemory-samples 5、hz 10 |
| 持久化 | 关闭 |

## 数据

- 设置键（无 TTL）：`settings:theme`（实验一），`settings:panel:01…20`，值 1 KB（实验二）。
- 预览键（有 TTL）：`preview:frame:N`（PX 1500，实验一），`preview:old:001…200` 与 `preview:new:001…120`（EX 3600，值 1 KB，实验二）。

## 实验一：自然过期

| 步骤 | 命令 | 实测 |
| --- | --- | --- |
| A 访问时发现 | `DEBUG SET-ACTIVE-EXPIRE 0`；`SET preview:frame:1 png-bytes PX 1500`；`TTL settings:theme` | TTL 为 -1，PTTL 约 1490 |
| | 等 2 s；`DBSIZE`；`INFO stats` | DBSIZE 2，expired_keys 0（已到期但仍在） |
| | `GET preview:frame:1` | (nil)；之后 DBSIZE 1，expired_keys 1，TTL 为 -2 |
| B 后台抽查 | 主动过期保持默认开启；写 100 个 PX 1500 预览键，不再碰它们 | 写后 DBSIZE 101，expired_keys 0 |
| | 等 3 s；`DBSIZE`；`INFO stats` | DBSIZE 1，expired_keys 100；settings:theme 还在，TTL -1 |

## 实验二：maxmemory 压力

1. 预热：先把实验要用的命令各执行一次。Redis 第一次执行某个命令时会为它分配延迟统计（latency-tracking 默认开启），这部分和数据无关，不预热会吃掉余量。
2. 装载 20 个设置键和 200 个预览键，读 `INFO memory` 的 `used_memory`，`CONFIG SET maxmemory <used_memory + 65536>`。第 1 轮 allkeys：used_memory 1477728，maxmemory 1543264（约 1.5 MB）。
3. 再写 120 个 `preview:new:*`（EX 3600）。写完先把 maxmemory 改回 0 再清点，否则清点时新建的客户端连接也占内存，可能再触发逐出，数字对不上。

| 轮 | 策略 | 新写入 | expired_keys | evicted_keys | 设置键剩余 | 被逐出的 settings:panel |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | allkeys-random | 120 OK | 0 | 72 | 14/20 | 05 08 11 12 14 16 |
| 1 | volatile-random | 120 OK | 0 | 72 | 20/20 | 无 |
| 1 | noeviction | 48 OK，72 OOM（第一次失败在 preview:new:047） | 0 | 0 | 20/20 | 无 |
| 2 | allkeys-random | 120 OK | 0 | 72 | 15/20 | 01 05 08 13 16 |
| 2 | volatile-random | 120 OK | 0 | 72 | 20/20 | 无 |
| 2 | noeviction | 48 OK，72 OOM（047） | 0 | 0 | 20/20 | 无 |
| 3 | allkeys-random | 120 OK | 0 | 73 | 15/20 | 01 04 06 12 20 |
| 3 | volatile-random | 120 OK | 0 | 72 | 20/20 | 无 |
| 3 | noeviction | 48 OK，72 OOM（047） | 0 | 0 | 20/20 | 无 |

- 写入前 `TTL preview:old:001` 为 3600，全程 expired_keys 为 0：逐出发生时没有任何键到期。
- noeviction 的 OOM 错误：`OOM command not allowed when used memory > 'maxmemory'.`。第一次失败之后又有 2 次写入成功（内存在上限附近波动），所以总共 48 个成功。`STRLEN settings:panel:01` 照常读到 1024。
- D：volatile-random，只有 20 个无 TTL 设置键，再写无 TTL 的 `settings:extra:*`：写成 48 个后返回 OOM，evicted_keys 0。没有带 TTL 的候选时，volatile 策略的表现和 noeviction 一样。

用 `*-random` 是为了让两种策略只在「候选范围」上不同。LRU / LFU / LRM 不改范围，只改在范围里怎么挑；挑法换了，被删的具体键会不同。

## 结论边界

- 结论只对本机这份数据成立：Redis 8.10.1、libc 分配器、1 KB 值、64 KB 余量。被逐出的数量取决于余量和每个键的实际占用。
- `maxmemory` 按 Redis 自己统计的 `used_memory` 比较，与整机内存是否耗尽无关。复制和 AOF 的缓冲不计入（见官方 Key eviction 文档）。
- `DEBUG SET-ACTIVE-EXPIRE` 只用于实验，生产实例不要开 debug 命令。

## 参考

- Redis 官方 EXPIRE 文档，附录 How Redis expires keys：https://redis.io/docs/latest/commands/expire/
- Redis 官方 Key eviction：https://redis.io/docs/latest/develop/reference/eviction/
