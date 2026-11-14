# 第 01 集 · 一条 SET 在 Redis 里经过了什么？

视频成片已完成，投稿后补链接。

跟着 `SET user:42 "Alice"` 从客户端走到 Redis。看完应能解释三件事：命令怎样更新内存、收到 OK 时可以确认什么，以及持久化、复制、哨兵和集群分别解决的问题。

| 视频段落 | 对照笔记 |
| --- | --- |
| 开场与架构 | 客户端发出 SET，Redis 接收请求、执行命令并写回响应。 |
| 事件循环与协议解析 | 事件循环处理就绪事件，协议解析得到命令及参数，命令表负责找到对应的实现。 |
| 内存与编码 | Redis 把键和值存入内存。数据类型描述对外行为，编码描述内部表示。 |
| 过期与淘汰 | TTL 处理已到期的键，内存不足时的逐出由 maxmemory 策略决定。 |
| 持久化 | RDB 保存某一时刻的快照，AOF 记录写操作以便重放。实际恢复点取决于配置和故障类型。 |
| 复制、哨兵与集群 | 复制提供副本，哨兵协调故障切换，集群用槽将键分配到不同节点。 |
| 片尾回顾 | 从写入内存到恢复、切换与分片，分别理解每层的职责。 |

在自己的本地测试 Redis 实例运行：

```sh
redis-cli SET redis-series:ep01:user:42 Alice
redis-cli GET redis-series:ep01:user:42
redis-cli TYPE redis-series:ep01:user:42
redis-cli DEL redis-series:ep01:user:42
```

预期依次看到 `OK`、`Alice`、`string` 和 `1`。练习验证的是写入、读取和类型。单凭这些返回值无法判断断电后能恢复到哪里，也无法知道副本是否已经收到这次写入。

复习时试着回答：如果这条 SET 已返回 OK，为什么仍要单独讨论持久化配置和复制进度？

## 1. 从客户端到命令执行

客户端通常通过 TCP 把命令编码成 RESP。下面是视频里这条 SET 的请求示意，每行实际以 CRLF 结尾。长度按字节计算，引号是客户端输入的分隔语法，值本身只有 Alice 这五个字节。

```text
*3
$3
SET
$7
user:42
$5
Alice
```

Redis 把读到的字节放进客户端输入缓冲区。一个 TCP 读操作可能只拿到半条命令，也可能读到好几条。解析器依靠 RESP 的长度和边界拆出命令及参数，再查命令表，进行参数、权限等检查，最后执行 SET。成功时的简单字符串响应是 `+OK` 加 CRLF。

事件循环可以同时关注许多连接的就绪状态。普通命令的核心执行主要在主线程串行进行。网络 I/O 线程和持久化后台任务是另外的工作。一个执行时间很长的命令占住主线程时，其他客户端即使已经发来请求，也要等待执行机会。排查时，客户端耗时可以包含网络、排队和执行，SLOWLOG 记录的是命令执行耗时。参见 [RESP 协议](https://redis.io/docs/latest/develop/reference/protocol-spec/) 和 [SLOWLOG](https://redis.io/docs/latest/commands/slowlog/)。

## 2. 写入内存后发生什么

`SET` 会设置字符串值，并可覆盖已有值。对外类型和内部编码分开理解。比如两个键的 `TYPE` 都是 `string`，一个值却可能以整数编码保存。应用通常按类型使用命令，排查空间或延迟时才观察实际编码。

数据过期和内存逐出也要分开看。TTL 给键设置到期时间，Redis 会在访问时判断，并周期性检查过期键。逐出发生在达到内存限制时，哪些键有资格被选中取决于策略。某些配置下写请求会报错。另一个容易漏掉的细节是，普通 SET 覆盖键时会清掉旧 TTL，想保留可以使用 `KEEPTTL`。参见 [SET](https://redis.io/docs/latest/commands/set/) 和 [键逐出](https://redis.io/docs/latest/develop/reference/eviction/)。

在隔离的测试实例里执行下面几条命令，第二条 SET 在一分钟内执行：

```sh
redis-cli SET redis-series:ep01:badge 42 EX 60
redis-cli TTL redis-series:ep01:badge
redis-cli OBJECT ENCODING redis-series:ep01:badge
redis-cli SET redis-series:ep01:badge bronze KEEPTTL
redis-cli TTL redis-series:ep01:badge
redis-cli SET redis-series:ep01:badge silver
redis-cli TTL redis-series:ep01:badge
redis-cli DEL redis-series:ep01:badge
```

前两次 TTL 查询应返回剩余秒数，最后一次返回 `-1`，表示键仍存在但没有过期时间。若键已不存在，TTL 返回 `-2`。注意每次读取时计时都可能继续减少。编码是实际实例的观察值。

## 3. 收到 OK 后，分别问三个问题

| 问题 | 去哪里找答案 |
| --- | --- |
| 这个实例现在能读到吗？ | 看命令是否成功，或在同一个实例读取该键。 |
| 重启时可以恢复到哪一步？ | 看 RDB 快照时点、AOF 是否启用、同步策略，以及故障类型。 |
| 切换到副本之后还能看到吗？ | 看写入是否已复制到最终接管的节点，再结合故障切换过程判断。 |

RDB 是某个时点的数据快照。AOF 记录用于恢复数据集的写操作，恢复时重放。两者可以组合使用。普通 SET 的返回值里没有恢复点，也没有副本进度。Redis 的基础复制机制是异步的，副本暂时落后时，主节点可能已经返回 OK。参见 [持久化](https://redis.io/docs/latest/operate/oss_and_stack/management/persistence/) 和 [复制](https://redis.io/docs/latest/operate/oss_and_stack/management/replication/)。

## 4. 为什么还有哨兵和集群

- **复制**回答“另一台机器有没有这份数据”。副本断线后，能否继续增量同步取决于复制历史和所需数据是否仍可用。
- **哨兵**回答“主节点故障后，由谁协调副本提升和客户端重新发现主节点”。它用于非 Cluster 的高可用部署，客户端仍直接连接数据节点。
- **集群**回答“这个键应该送到哪一台主节点”。Redis Cluster 把键映射到 16384 个槽，再把槽分配给节点。集群客户端会按槽路由，收到 MOVED 时更新路由信息。集群本身也可以配置副本，并处理故障切换。

可以用 `CLUSTER KEYSLOT` 在启用 Cluster 的测试节点对比 `cart:{42}:items` 和 `cart:{42}:meta`。两者共享哈希标签 `42`，因此返回同一个槽。这个练习只验证落槽规则。参见 [Sentinel](https://redis.io/docs/latest/operate/oss_and_stack/management/sentinel/) 和 [Cluster 规范](https://redis.io/docs/latest/operate/oss_and_stack/reference/cluster-spec/)。

## 自测

1. 为什么客户端耗时很长时，SLOWLOG 可能没有对应记录？
2. 为什么普通 SET 之后，键的 TTL 会从正数变成 `-1`？
3. 主节点回复 OK 后立即故障，哪些信息能帮助判断新主节点是否保留该写入？

参考思路：检查时间花在网络、排队还是执行。检查覆盖写是否保留原 TTL。检查最终接管节点和它已收到的复制进度，并把这件事与原实例能否从磁盘恢复分开判断。
