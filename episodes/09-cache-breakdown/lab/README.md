# 第 09 集实验 · 缓存击穿

隔离 Redis 8.10.1（端口 20002）。热点键 `station:7:departures` 到期后，屏障同时放行 8 个读请求。回源函数固定 80 ms 延迟并计数。第一轮各自回源，第二轮进程内按键合并。

```bash
python3 lab/run-lab.py
```

结果写入 `lab/results.txt`：各自回源 `db_hits=8`，合并后 `db_hits=1`，返回值均为 `7:18,7:32,7:55`。
