# 第 10 集 · 原子操作：两次报名成功，为什么余位只少了一个？

[实验环境和运行步骤](lab/README.md) · [实验输出](lab/results.txt)

上一集把多个读请求合并成一次查询，这一集换成两个人同时改一个值。视频先复现「先读后写」丢掉一次更新，再依次用 `DECR`、`WATCH` 重试和 Lua「有余位才扣减」把检查和修改放进 Redis 的一次执行。看完应能说清丢失更新发生在哪个间隙，以及三种做法各适合什么场景。

| 视频段落 | 对照阅读 |
| --- | --- |
| 案例 | [案例](#一案例) |
| GET 再 SET | [丢失更新](#二get-再-set丢掉一次更新) |
| DECR | [单命令原子](#三decr一次完成的减一) |
| WATCH | [乐观锁与重试](#四watch--multi--exec冲突就整批不执行) |
| Lua | [条件扣减](#五lua有余位才扣减) |
| 回到开头 | [选择与边界](#六怎么选与边界) |

## 一、案例

展馆小讲堂：键 `talk:18:seats`，初值 `2`，表示还有两个名额，两位观众各占一个。实验用隔离 Redis 8.10.1，端口 20003。

## 二、GET 再 SET：丢掉一次更新

两个客户端都先读，再各自在本地减一后写回：

```text
B GET -> 2
A GET -> 2
B SET 1 -> OK
A SET 1 -> OK
final GET -> 1
```

两次报名都成功了，余位只少一个。每条命令单独看都是原子的，但「读」和「写」之间有间隙，两个本地计算都以为自己是从 2 减到 1，后写的 1 盖掉了先写的 1。

## 三、DECR：一次完成的减一

```text
SET talk:18:seats 2
DECR -> 1
DECR -> 0
```

减一在 Redis 里一次完成，命令串行执行，中间插不进别人的写。两次报名，余位少两个。它的局限是不带条件：余位已经是 0 时再 `DECR` 会变成 -1。

## 四、WATCH + MULTI + EXEC：冲突就整批不执行

`WATCH` 是乐观锁：先监视键，读值、在客户端算新值，再用事务提交。提交时如果被监视的键已被别人改过，整个事务不执行。

```text
A WATCH -> OK          B WATCH -> OK
B GET -> 2             A GET -> 2
A MULTI / SET 1 -> QUEUED
A EXEC -> ['OK']                      # A 先提交，余位 1
B MULTI / SET 1 -> QUEUED
B EXEC -> None                        # 键被 A 改过，B 的事务没有执行
B WATCH -> OK; GET -> 1               # 重试：重新监视、重新读
B MULTI / SET 0 -> QUEUED
B EXEC -> ['OK']
final GET -> 0
```

`EXEC` 返回空（nil）表示事务因冲突被放弃，事务里排队的 SET 一条都没执行。客户端要自己重试，重新 WATCH、重新读。冲突频繁时重试成本会上升。

另一个常被误解的点：事务中排队的命令如果在执行时出错（例如对字符串做列表操作），Redis 不会回滚已执行的命令，其余命令照常执行。`WATCH` 冲突和运行错误是两回事。

## 五、Lua：有余位才扣减

```lua
local n = tonumber(redis.call('GET', KEYS[1]) or '0')
if n <= 0 then return {0, 'full'} end
n = redis.call('DECR', KEYS[1])
return {n, 'ok'}
```

```text
EVAL1 -> 1 ok
EVAL2 -> 0 ok
EVAL3 extra -> 0 full
final GET -> 0
```

检查和扣减在同一个脚本里执行，脚本运行期间其他命令不会插进来。额满后返回 `full`，余位不会变成负数。

## 六、怎么选与边界

| 做法 | 适合 | 注意 |
| --- | --- | --- |
| `INCR` / `DECR` / `INCRBY` | 无条件计数 | 不检查下限 |
| `WATCH` + 事务 | 需要在客户端算新值、冲突不频繁 | 冲突时整批不执行，要写重试循环 |
| Lua 脚本或 Function | 条件判断加修改，一次完成 | 脚本要短，长脚本会阻塞其他命令（见第 07 集） |

实际开发里，余位这类计数不要 `GET` 再 `SET`，把检查和扣减放进一次原子操作。

边界：这里的原子性只在一个 Redis 实例内成立。集群里多键操作要求同槽（见第 06 集）。工作一旦移到 Redis 外面，比如渲染一张图再写结果，Redis 内的原子操作就管不到了，这是下一集的内容。

参考：[事务](https://redis.io/docs/latest/develop/using-commands/transactions/)、[Lua 脚本](https://redis.io/docs/latest/develop/programmability/eval-intro/)。

## 复习

1. GET 和 SET 各自都是原子的，为什么组合起来会丢更新？
2. `B EXEC` 返回 nil 时，事务里的 SET 执行了吗？
3. 只用 `DECR`，额满后再报名会怎样？
