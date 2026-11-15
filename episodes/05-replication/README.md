# 第 05 集 · 复制与哨兵：主节点回了 OK，副本接手后这笔写入还在吗？

本笔记以 Cursor 版视频为主线：[Cursor 版实验](lab-cursor/README.md) · [实验输出](lab-cursor/results.txt)

另有一版用 TCP 代理切断复制链路的 Kiro 版实验，记录更细，作为对照：[Kiro 版实验与复现步骤](lab/README.md) · [两轮输出](lab/results/)

上一集看了单机重启能找回哪些写入，这一集加上副本和哨兵。视频用一块共享画板，依次写一条已复制的蓝线、断开复制、写一条没复制的红线，最后让 Sentinel 把副本提升为新主。看完应能说清：异步复制的丢写窗口在哪里，`WAIT` 的返回值告诉你什么，故障切换中 Sentinel 和客户端各做了哪一步。

| 视频段落 | 对照阅读 |
| --- | --- |
| 案例与拓扑 | [案例与拓扑](#一案例与拓扑) |
| 第一步：蓝线已复制 | [蓝线](#二第一步蓝线写入并确认) |
| 第二步：断复制 | [断开复制](#三第二步断开复制链路) |
| 红线未复制 | [红线](#四红线主节点回-ok副本没收到) |
| 第三步：故障切换 | [Sentinel 切换](#五第三步停掉旧主sentinel-切换) |
| 切换后读写 | [切换之后](#六切换之后) |
| 回到开头 | [机制与边界](#七为什么会丢wait-能做什么) |

## 一、案例与拓扑

画板上每画一条线存一个键：

| 键 | 值 | 角色 |
| --- | --- | --- |
| `board:line:01` | `blue` | 已复制到副本、`WAIT` 确认过的写入 |
| `board:line:02` | `red` | 主节点回了 OK、副本没收到的写入 |
| `board:line:03` | `green` | 切换后写到新主的写入 |

本机拓扑（Redis 8.10.1，临时目录，结束清理）：

| 角色 | 地址 |
| --- | --- |
| 主节点 | `127.0.0.1:17001` |
| 副本 | `127.0.0.1:17002` |
| Sentinel | `27001`–`27003`，监控名 `board-master`，quorum 2 |

客户端只写主节点。主节点执行写入、回 OK，然后把写入异步发给副本。quorum 2 表示至少 2 个 Sentinel 都认为主节点不可达，才判定客观下线。

## 二、第一步：蓝线写入并确认

```text
SET board:line:01 blue  -> OK
WAIT 1 1000             -> 1
主节点 GET board:line:01 -> blue
副本   GET board:line:01 -> blue
```

`WAIT numreplicas timeout` 阻塞当前连接，直到至少 `numreplicas` 个副本确认收到这条连接之前的所有写入，或者超时（毫秒）。它返回实际确认的副本数。这里返回 1，说明蓝线已到副本。

## 三、第二步：断开复制链路

Cursor 版在副本上执行 `REPLICAOF NO ONE`：

```text
REPLICAOF NO ONE（副本上） -> OK
主节点 connected_slaves   -> 0
副本 role                 -> master
```

复制关系断了，三个 Sentinel 仍能连上两端继续监测。

两版断开方式不同，读结果时要分开：

- **Cursor 版** 用 `REPLICAOF NO ONE`，副本自己变成了 master，复制关系从副本一侧解除。
- **Kiro 版** 让复制连接经过一个小 TCP 代理，对代理发 SIGKILL，只断复制网络，副本仍是 `slave`、`master_link_status:down`，Sentinel 看到的拓扑不变。这更接近「复制网络断了但节点都活着」的真实故障。实测断开后主节点 `master_repl_offset=575`，副本 `slave_repl_offset=496`，差距就是没复制过去的那段。

## 四、红线：主节点回 OK，副本没收到

```text
SET board:line:02 red    -> OK
WAIT 1 500               -> 0
主节点 GET board:line:02 -> red
副本   GET board:line:02 -> (nil)
```

主节点照样回 OK。`WAIT` 等了半秒返回 0，客户端已经拿到了「没有副本确认」这个信号。红线只在旧主上。

## 五、第三步：停掉旧主，Sentinel 切换

停掉旧主后，Sentinel 的流程：

1. 每个 Sentinel 各自发现主节点连不上（超过 `down-after-milliseconds`），标记主观下线 `+sdown`。
2. 达到 quorum，判定客观下线 `+odown`。
3. Sentinel 之间选出领头者（需要多数 Sentinel 授权），由它选择副本、提升为新主（`+promoted-slave`），并公布新地址（`+switch-master`）。

Cursor 版实测：

```text
SENTINEL get-master-addr-by-name board-master -> 127.0.0.1 17002
ROLE（17002） -> master
```

Kiro 版的日志里能看到完整事件序列，旧主停掉后约 2.82 秒，三个 Sentinel 给出的主地址都换成了原副本。具体耗时取决于 `down-after-milliseconds` 等配置。

客户端要重新向 Sentinel 询问主地址，再连到新主。这一步由客户端完成，支持 Sentinel 的客户端库会自动处理。

## 六、切换之后

```text
GET board:line:01        -> blue
GET board:line:02        -> (nil)
SET board:line:03 green  -> OK
GET board:line:03        -> green
```

画板能继续用，但少了红线。旧主回过 OK 的这笔写入，副本从来没收到，切换后它就不存在了。

## 七、为什么会丢：WAIT 能做什么

Redis 的复制是异步的：主节点先回 OK，再把写入发给副本。中间这段时间就是丢写窗口。主节点在窗口里挂掉、副本被提升，窗口里的写入就丢了。

`WAIT` 能做的：

- 告诉你这次有几个副本确认收到，客户端据此决定重试、报警或降级。
- 它不让 Redis 变成强一致。官方文档也说明，某些故障下，`WAIT` 确认过的写入在切换后仍可能丢失，例如确认了的副本没有被选中提升。

故障切换里三件事分别由谁做：Sentinel 探测故障，Sentinel 提升新主，客户端重新发现地址。

实际应用：

- 对丢一笔就不可接受的写入，不要只看 SET 的 OK。至少检查 `WAIT` 的返回值，并在应用层准备补偿或幂等重试。
- `min-replicas-to-write` 和 `min-replicas-max-lag` 可以让主节点在副本不足或延迟过大时拒绝写入，缩小丢写窗口，代价是可用性。本集没有实测这两个配置。
- 确认客户端支持 Sentinel 发现和重连，并测试切换期间的报错和重试。

参考：[复制](https://redis.io/docs/latest/operate/oss_and_stack/management/replication/)、[WAIT](https://redis.io/docs/latest/commands/wait/)、[Sentinel](https://redis.io/docs/latest/operate/oss_and_stack/management/sentinel/)。

## 复习

1. 红线的 `WAIT` 返回 0，客户端在那一刻能知道什么？
2. 两版实验分别用什么方式断开复制？对副本的角色有什么不同影响？
3. `WAIT` 返回 1 的写入，切换后一定还在吗？
