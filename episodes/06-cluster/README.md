# 第 06 集 · Redis Cluster：新节点已上线，旧键为什么还要搬？

[实验与复现步骤](lab/README.md) · [实验输出](lab/results.txt)

上一集让副本接手了故障的主节点，这一集把数据分给更多主节点。视频先在三主集群里写两条渲染任务键，再加入一个空主节点，然后把含案例键的一个槽手动迁过去。看完应能回答：为什么加节点不会让旧键自动过去，迁移的每一步各改了什么，以及客户端在过程中看到的 `MOVED` 和 `ASK` 有什么不同。

| 视频段落 | 对照阅读 |
| --- | --- |
| 案例键与 hash tag | [键跟槽走](#一键跟槽走不跟节点走) |
| 三主集群与槽号 | [算槽与找主人](#二算槽与找主人) |
| 加入空主节点 | [新主刚加入：零键零槽](#三新主刚加入零键零槽) |
| 经典迁移与 ASK 窗口 | [迁移三步与 ASK](#四迁移三步标记搬键提交) |
| 提交后的 MOVED | [提交之后](#五提交之后moved-与客户端路由) |
| 同槽与跨槽多键 | [多键限制与 hash tag](#六多键限制与-hash-tag) |
| 回到开头 | [实际应用与边界](#七实际应用与边界) |

## 一、键跟槽走，不跟节点走

Redis Cluster 把键空间分成 16384 个槽。一个键落在哪个槽，由键名的 CRC16 对 16384 取模算出，这个结果和集群里有几个节点无关。会变的是「这个槽归哪个主节点管」。

案例是渲染队列元数据：

| 键 | 值 | 含义 |
| --- | --- | --- |
| `render:{job42}:state` | `queued` | 42 号任务在排队 |
| `render:{job42}:owner` | `alice` | 任务负责人 |
| `render:job99:state` | `queued` | 对照键，没有 hash tag |

花括号里的 `job42` 是 hash tag。键名里有非空的 `{…}` 时，只用第一对花括号里的内容算槽，所以前两个键必然同槽。

## 二、算槽与找主人

实验在本机起 3 个主节点（18001–18003），没有副本，Redis 8.10.1。`redis-cli --cluster create` 把槽平均切开：

| 槽范围 | 主人 |
| --- | --- |
| 0–5460 | 18001 |
| 5461–10922 | 18002 |
| 10923–16383 | 18003 |

```sh
redis-cli -p 18001 CLUSTER KEYSLOT 'render:{job42}:state'   # 14341
redis-cli -p 18001 CLUSTER KEYSLOT 'render:{job42}:owner'   # 14341
redis-cli -p 18001 CLUSTER KEYSLOT 'render:job99:state'     # 6024
```

14341 在 10923–16383，主人是 18003，所以在 18003 上 `GET render:{job42}:state` 读到 `queued`。在 shell 里键名要加引号，避免花括号被 shell 展开。

## 三、新主刚加入：零键零槽

```sh
redis-cli --cluster add-node 127.0.0.1:18004 127.0.0.1:18001
```

`add-node` 只让 18004 加入集群、拿到完整的槽图，不给它分配任何槽，也不搬任何键。加入后：

- 14341 的主人仍是 18003，槽号也仍是 14341。
- 在 18004 上 `GET render:{job42}:state`，回 `MOVED 14341 127.0.0.1:18003`。18004 知道这个槽不归自己，把客户端指回主人。

18004 是实验新启动的空实例，加入时有零个本地键和零个槽。这里的 MOVED 只显示槽在当时归 18003，不能用来统计目标节点的本地键数。实验日志没有记录 DBSIZE，可以在刚加入时执行 `redis-cli -p 18004 DBSIZE` 直接验证。

## 四、迁移三步：标记、搬键、提交

视频按官方规范做了一次「经典」手动迁移，把槽 14341 从 18003（源）迁到 18004（目标）。

**1. 标记迁移状态。**

```sh
# 在源节点 18003
CLUSTER SETSLOT 14341 MIGRATING <18004 的节点 ID>
# 在目标节点 18004
CLUSTER SETSLOT 14341 IMPORTING <18003 的节点 ID>
```

这两条只改两端对这个槽的本地状态，槽归属还没变，集群其他节点仍认为 14341 属于 18003。

**2. 用 MIGRATE 搬键。**

```sh
# 在源节点 18003，两个键各执行一次
MIGRATE 127.0.0.1 18004 'render:{job42}:state' 0 5000
MIGRATE 127.0.0.1 18004 'render:{job42}:owner' 0 5000
```

参数依次是目标地址、端口、键、目标库号（Cluster 只有 0 号库）、超时毫秒数。`MIGRATE` 把键序列化发给目标，目标写入成功后源端删除这个键，对这一个键是原子的。两次都回 `OK`。真实迁移会用 `CLUSTER GETKEYSINSLOT` 分批取键，或用 `MIGRATE … KEYS k1 k2 …` 一次搬多个，实验只有两个键。

**3. 迁移窗口里的 ASK。** 此时键已经在 18004，归属还在 18003。实验在这个窗口里读了三次：

| 在哪里读 | 实测回复 | 说明 |
| --- | --- | --- |
| 源 18003 `GET` | `ASK 14341 127.0.0.1:18004` | 源节点处于 MIGRATING，本地找不到这个键，告诉客户端这一次去目标问 |
| 目标 18004 直接 `GET` | `MOVED 14341 127.0.0.1:18003` | 目标认为槽还不归自己，指回旧主 |
| 目标 18004 先 `ASKING` 再 `GET` | `OK` `queued` | `OK` 是 ASKING 的回复，`queued` 是 GET 的结果 |

ASKING 在这里证明了「键已经搬过去，但归属没提交」：只有带上 ASKING 这个一次性标记，处于 IMPORTING 的目标才肯为一个不归自己的槽回答请求。不带 ASKING 就被 MOVED 指回，说明槽图还没变；带上就读到 `queued`，说明数据已在目标。ASKING 只对紧接着的下一条命令有效，客户端收到 ASK 时也不应该更新自己的槽缓存。

**4. 提交归属。**

```sh
CLUSTER SETSLOT 14341 NODE <18004 的节点 ID>
```

实验先在目标 18004 执行，再在源 18003 执行，最后在其余节点执行，都回 `OK`。`SETSLOT … NODE` 才是真正把 14341 记到 18004 名下的一步，同时清掉两端的 MIGRATING / IMPORTING 状态。先在目标提交，是为了让目标先认领槽；源提交后不再回 ASK，而回 MOVED。新配置也会通过集群总线传播，实验里对其余节点显式执行，是为了不等传播。

## 五、提交之后：MOVED 与客户端路由

| 读法 | 实测回复 |
| --- | --- |
| 旧主 18003 `GET render:{job42}:state` | `MOVED 14341 127.0.0.1:18004` |
| `redis-cli -c -p 18001 GET render:{job42}:state` | `queued` |
| 新主 18004 `GET` state / owner | `queued` / `alice` |

`-c` 让 `redis-cli` 跟随重定向，像集群客户端一样把请求转到正确的节点。

| | ASK | MOVED |
| --- | --- | --- |
| 何时出现 | 槽迁移中，源节点上找不到键 | 槽归属已确定，请求发错了节点 |
| 客户端该做什么 | 只对这一次请求，先发 ASKING，再到目标重试 | 更新本地槽缓存，以后这个槽直接发到新主人 |
| 持续性 | 临时 | 永久，直到下次归属变化 |

正常的集群客户端会缓存槽图，收到 MOVED 后刷新。迁移期间一部分请求会多一次往返，这是迁移的代价之一。

## 六、多键限制与 hash tag

```sh
# 在新主 18004
MGET 'render:{job42}:state' 'render:{job42}:owner'   # queued alice
MGET 'render:{job42}:state' 'render:job99:state'     # CROSSSLOT Keys in request don't hash to the same slot
```

同槽的多键命令可以在一个节点上一次执行；14341 和 6024 跨槽，集群直接返回 `CROSSSLOT`。`MSET`、事务、Lua 脚本里的多键操作同样要求所有键同槽。

hash tag 能把需要一起操作的键放进同一个槽，但标签选得太粗（例如所有任务都用 `{render}`）会把负载堆到一个槽、一个节点上，抵消分片的意义。按业务实体（这里是任务 ID）打标签通常更合适。

## 七、实际应用与边界

- 生产扩容一般用 `redis-cli --cluster reshard` 或 `rebalance`，它们按同样的「MIGRATING / IMPORTING → MIGRATE → SETSLOT NODE」流程逐槽、逐批搬键。手动走一遍是为了看清每一步改了什么。
- 迁移期间客户端可能遇到 ASK，要确认所用客户端支持 ASK 和 ASKING。只认 MOVED 的客户端在迁移窗口里会读写失败。
- 大键（例如很大的 Hash）用 `MIGRATE` 搬时会阻塞源和目标一段时间，迁移前要评估键的大小，并合理设置超时。
- 跨槽多键操作在迁移中也受影响：同一个槽的键若一部分已搬走，多键命令可能返回 `TRYAGAIN`。实验没有测这种情况。
- 实验没有副本，也没有在迁移中途注入故障。Redis 新版本另有原子槽迁移相关的命令，本集没有使用，命令和语义以对应版本的官方文档为准。

参考：[Cluster 规范](https://redis.io/docs/latest/operate/oss_and_stack/reference/cluster-spec/)、[CLUSTER SETSLOT](https://redis.io/docs/latest/commands/cluster-setslot/)、[MIGRATE](https://redis.io/docs/latest/commands/migrate/)、[ASKING](https://redis.io/docs/latest/commands/asking/)。

## 复习

1. 加入 18004 之后，`render:{job42}:state` 的槽号变了吗？为什么还读不到？
2. 迁移窗口里，为什么同一个目标节点对 GET 回 MOVED，加了 ASKING 却能读到？
3. 客户端收到 ASK 和收到 MOVED，对本地槽缓存的处理有什么不同？
