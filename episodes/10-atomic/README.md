# Redis 第 10 集｜原子操作

隔离 Redis 8.10.1（端口 20003）。键 `talk:18:seats=2`。先复现 GET/SET 丢失更新，再测 DECR、WATCH/MULTI/EXEC 冲突与重试，最后用 Lua「有余位才扣减」。

- [实验环境和运行步骤](lab/README.md)
- [实验输出](lab/results.txt)
