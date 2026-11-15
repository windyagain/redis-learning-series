# 第 08 集 · 旁路缓存：数据库更新成功，旧值怎么又回到缓存？

[实验环境和运行步骤](lab/README.md) · [实验输出](lab/results.txt)

上一集看了请求为什么会等，这一集看等待怎样改变两个请求的顺序。视频用一个读请求和一个写请求，加人为屏障稳定复现「读到旧值 → 数据库提交新值 → 删除缓存 → 旧值回填」，然后讨论 TTL 能做什么，以及用版本水位拒绝旧回填。看完应能说清旧值是谁写回缓存的，以及删缓存、TTL、版本校验各自的职责。

| 视频段落 | 对照阅读 |
| --- | --- |
| 旁路缓存与案例 | [模式与案例](#一旁路缓存与案例) |
| 四步交错 | [复现](#二复现旧值回填的四步) |
| 两端对照 | [结果](#三看两端数据库对缓存错) |
| TTL 兜底 | [TTL](#四ttl-能做什么) |
| 版本水位 | [版本校验](#五版本水位拒绝旧回填) |
| 回到开头 | [实际应用与边界](#六实际应用与边界) |

## 一、旁路缓存与案例

旁路缓存（cache-aside）：读时先查缓存，未命中就查数据库，再把结果填回缓存；写时先改数据库，再删缓存。数据库是准的，缓存只是一份可过期的副本。

案例是排练室预约：键 `room:7:booking`，值 `free` 表示空闲，`booked` 表示已预约。本地 SQLite 保存真实状态和版本号，Redis 8.10.1（端口 20001）保存查询结果。

## 二、复现：旧值回填的四步

两个线程用事件屏障固定交错顺序：

```text
R GET room:7:booking          -> (nil)          # 缓存未命中
R SQLite SELECT               -> status=free ver=1
                                                 # 读请求拿到旧值后暂停
W SQLite UPDATE booked        -> status=booked ver=2
W DEL room:7:booking          -> 0               # 缓存本来就空
R SET room:7:booking free     -> OK              # 恢复读请求，回填旧值
```

关键点：`DEL` 发生时，旧值已经在读请求手里。删缓存只能删掉已经在 Redis 里的东西，挡不住之后才到的回填。`DEL` 返回 0 也说明删的那一刻缓存里什么都没有。

## 三、看两端：数据库对，缓存错

```text
AFTER db=booked ver=2 cache=free
```

数据库更新成功了，缓存里的 `free` 来自读请求自己的回填，不是写请求写的。之后的读会把 `free` 当成最新状态，预约看起来还能抢。

## 四、TTL 能做什么

给回填加 TTL，比如 `SET room:7:booking free EX 30`，错的缓存最多活 30 秒，不会永远留着。

TTL 是兜底：它不阻止这次回填发生，30 秒内读到的仍可能是旧值。窗口设短可以限制错缓存的寿命，代价是命中率下降、回源增加。实验输出里的 TTL 一行是说明，没有实际计时验证 30 秒后的过期。

## 五、版本水位：拒绝旧回填

第二轮在缓存值之外放一个版本水位键 `room:7:booking:ver`。写路径在改库之后把水位抬到新版本，并写入新值：

```text
W2 SQLite UPDATE booked -> status=booked ver=2
W2 DEL room:7:booking -> 0; SET room:7:booking:ver 2; SET room:7:booking booked -> OK
```

读请求回填时不再直接 SET，而是用 Lua 带着自己读到的版本做条件写：

```lua
local cur = tonumber(redis.call('GET', KEYS[2]) or '0')
local incoming = tonumber(ARGV[2])
if incoming > cur then
  redis.call('SET', KEYS[1], ARGV[1])
  redis.call('SET', KEYS[2], incoming)
  return 'accepted'
end
return 'rejected'
```

```text
R2 EVAL fill status=free ver=1 -> rejected
AFTER2 db=booked ver=2 cache=booked ver_key=2
```

1 不大于 2，旧回填被拒绝，缓存仍是 `booked`。比较和写入在同一个脚本里执行，中间插不进别的命令。

要点：水位必须跟写路径一起抬。如果写路径只删缓存、不抬水位，读请求带着版本 1 来回填，脚本看到的水位还是旧的，旧回填照样成功。

## 六、实际应用与边界

- 删缓存是必要的，但不能把「先改库再删缓存」说成强一致。
- 回填要带上读到的数据版本（行版本号、更新时间等），用条件写拒绝更旧的版本。
- TTL 始终保留，作为所有机制失效时的兜底。
- 屏障只用来稳定复现这一种交错，线上不会故意等，但 GC 停顿、慢查询、网络抖动都可能造成同样的顺序。
- 实验是单个 Redis 加单个 SQLite。水位键自身的过期、淘汰、跨实例部署，以及数据库主从延迟下读到旧版本的情况，本集没有测。

## 复习

1. 写请求明明删了缓存，旧值是从哪里回来的？
2. TTL 30 秒能防止这次回填吗？它限制的是什么？
3. 写路径只删缓存、不抬水位，版本校验还有效吗？
