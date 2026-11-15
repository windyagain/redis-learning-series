# 第 03 集 · TTL 与淘汰：键到期和内存到上限，删的是同一批键吗？

[实验与复现步骤](lab/README.md) · [三轮原始输出](lab/results/run-1.txt)

上一集看了同样的数据怎么存更省内存，这一集问：键到期时和内存达到 `maxmemory` 时，Redis 分别会删什么？视频用一个「调试预览工作台」分两段做实验，一段看到期，一段看内存上限。看完应能用 `INFO stats` 判断一个键是因为到期没的，还是被逐出的。

| 视频段落 | 对照阅读 |
| --- | --- |
| 案例：预览键与设置键 | [案例](#一案例两类键放在一起) |
| 自然过期：访问时发现 | [访问时发现](#二到期删除之一访问时发现) |
| 自然过期：后台抽查 | [后台主动过期](#三到期删除之二后台主动过期) |
| 内存上限与三种策略 | [逐出与候选范围](#四内存达到上限按策略逐出) |
| 随机策略复跑 | [复跑差异](#五复跑为什么被删的键不一样) |
| 回到开头 | [实际应用与边界](#六实际应用与边界) |

## 一、案例：两类键放在一起

| 键 | TTL | 角色 |
| --- | --- | --- |
| `preview:*` | 有 | 短期预览缓存，过一会儿就该消失 |
| `settings:*` | 无（`TTL` 返回 `-1`） | 长期面板设置 |

两类键共存，正好能看出两种删除的范围不同。实验每段都启动一个只开本地 Unix socket、不监听 TCP 端口、不落盘的 Redis 8.10.1，做完即删。

## 二、到期删除之一：访问时发现

为了只留「访问」这一条路，实验先用调试命令关掉后台主动过期：

```sh
DEBUG SET-ACTIVE-EXPIRE 0        # 仅实验用，需要 enable-debug-command
SET preview:frame:1 png-bytes PX 1500
TTL settings:theme               # -1，没有过期时间
```

| 时刻 | 观察 | 实测 |
| --- | --- | --- |
| 刚写入 | `PTTL preview:frame:1` | 1492 |
| 等 2 秒 | `DBSIZE` / `expired_keys` | 2 / 0：键已到期，仍在内存里 |
| `GET preview:frame:1` | 返回 | `(nil)` |
| GET 之后 | `DBSIZE` / `expired_keys` | 1 / 1，`TTL` 变为 `-2` |

解读：到期的键在被访问时才被 Redis 发现并删除，这一次 `expired_keys` 加 1。对客户端来说，到期的键永远读不到，不论它是否已经从内存删掉。

## 三、到期删除之二：后台主动过期

如果没有人再读呢？第二段保持主动过期为默认开启，写 100 个 `PX 1500` 的预览键，然后谁都不碰。

| 时刻 | `DBSIZE` | `expired_keys` |
| --- | --- | --- |
| 写入后 | 101 | 0 |
| 等 3 秒 | 1 | 100 |

剩下的 1 个是 `settings:theme`，`TTL` 仍是 `-1`。后台会定期抽查带过期时间的键，把到期的删掉。抽查按频率和时间预算工作，到期键被清理的时刻不是精确的，大量键同时到期时可能有一段延迟。

结论：到期删除只看 TTL，只删「设了过期而且时间已到」的键。

## 四、内存达到上限：按策略逐出

`maxmemory` 是给 Redis 划的一条线，按 Redis 自己统计的 `used_memory` 比较，与整机内存是否用完无关。实验机器有 32 GB 内存，这条线只设了约 1.5 MB。

阈值按实测设定：装好 20 个 1 KB 的设置键和 200 个 1 KB 的预览键（`EX 3600`），读 `used_memory`，再加 64 KB 作为 `maxmemory`。然后再写 120 个新预览键。所有预览键的 TTL 都是 1 小时，实验期间没有任何键到期。

同样数据换三种策略，第 1 轮实测：

| 策略 | 候选范围 | 新写入 | `expired_keys` | `evicted_keys` | 设置键剩余 |
| --- | --- | --- | --- | --- | --- |
| `allkeys-random` | 所有键 | 120 OK | 0 | 72 | 14/20 |
| `volatile-random` | 只有带 TTL 的键 | 120 OK | 0 | 72 | 20/20 |
| `noeviction` | 不逐出 | 48 OK，72 次 OOM | 0 | 0 | 20/20 |

怎么读：

- `expired_keys` 全程为 0，`evicted_keys` 非 0，说明这一轮消失的键全部是被逐出的，它们的 TTL 还剩将近一小时。
- `allkeys-*` 下，没有 TTL 的设置键照样是候选，这一轮有 6 个被删。
- `noeviction` 不删键，需要增加内存的写入返回 `OOM command not allowed when used memory > 'maxmemory'.`，第一次失败在 `preview:new:047`。已有数据照常能读。
- 用 `*-random` 是为了让策略只在候选范围上不同。换成 LRU、LFU，范围不变，只是在范围里怎么挑不同。

还有一个容易忽略的情况：`volatile-*` 策略下，如果没有带 TTL 的键可删，表现就和 `noeviction` 一样。实验只留 20 个无 TTL 设置键再写无 TTL 的新键，写成 48 个后开始 OOM，`evicted_keys` 为 0。

## 五、复跑：为什么被删的键不一样

`allkeys-random` 跑了三轮，被逐出的设置键分别是 `05 08 11 12 14 16`、`01 05 08 13 16`、`01 04 06 12 20`，第 3 轮 `evicted_keys` 是 73。策略决定哪些键有资格被删，具体删哪一个取决于挑选算法和当时状态。所以：

- 不能断定某个键一定会被删，或一定不会被删。
- 不能说「没设 TTL 就安全」。在 `allkeys-*` 下它照样是候选。

## 六、实际应用与边界

| 情况 | 先看什么 |
| --- | --- |
| 键「不见了」 | `INFO stats` 的 `expired_keys` 和 `evicted_keys` 哪个在涨 |
| 写入报 OOM | `maxmemory-policy` 是否为 `noeviction`，或 `volatile-*` 下没有带 TTL 的候选 |
| 缓存与持久状态混放 | `allkeys-*` 会删到持久状态；`volatile-*` 保护无 TTL 键，但候选耗尽时写入失败。更稳的做法是分实例并分别评估容量 |

边界：

- 逐出数量取决于余量和每个键的实际占用，本实验的 72 只对 Redis 8.10.1、libc 分配器、1 KB 值和 64 KB 余量成立。
- 实验在逐出后先把 `maxmemory` 改回 0 再清点，否则清点用的新连接也占内存，可能再次触发逐出。
- `DEBUG SET-ACTIVE-EXPIRE` 只用于实验，生产实例不要开 debug 命令。
- 普通 `SET` 覆盖已有键会清掉旧 TTL，需要保留时用 `KEEPTTL`（见第 01 集）。

参考：[EXPIRE 与过期机制](https://redis.io/docs/latest/commands/expire/)、[Key eviction](https://redis.io/docs/latest/develop/reference/eviction/)。

## 复习

1. 关掉主动过期后，到期的键还占内存吗？什么时候才被删？
2. 一个键 TTL 还剩 58 分钟就消失了，`expired_keys` 没变，`evicted_keys` 涨了，说明什么？
3. `volatile-lru` 下所有键都没有 TTL，内存满了会发生什么？
