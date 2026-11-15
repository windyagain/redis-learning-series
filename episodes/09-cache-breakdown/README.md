# Redis 第 9 集｜缓存击穿

隔离 Redis 8.10.1（端口 20002）。热点键 `station:7:departures` 到期后，屏障同时放行 8 个读请求。回源函数固定 80 ms 延迟并计数。第一轮各自回源，第二轮进程内按键合并。

- [实验环境和运行步骤](lab/README.md)
- [实验输出](lab/results.txt)
