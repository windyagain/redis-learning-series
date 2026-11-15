# 第 07 集实验 · 慢命令排队

隔离实例（19001）上，客户端 B 先测空闲 GET，再在客户端 A 的有界 Lua 执行期间连续 GET `room:7:status`。计时用长连接，不含 `redis-cli` 进程开销。

```bash
bash lab/run-lab.sh
```

结果写入 `lab/results.txt`。循环次数按本机校准，使 EVAL 约 160 ms，且低于 `lua-time-limit`（5000 ms）。
