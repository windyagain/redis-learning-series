# Redis 第 7 集｜延迟排查

隔离实例（19001）上，客户端 B 先测空闲 GET，再在客户端 A 的有界 Lua 执行期间连续 GET `room:7:status`。计时用长连接，不含 `redis-cli` 进程开销。

- [实验环境和运行步骤](lab/README.md)
- [实验输出](lab/results.txt)
