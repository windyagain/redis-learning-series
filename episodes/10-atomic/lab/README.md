# 第 10 集实验 · 原子操作

隔离 Redis 8.10.1（端口 20003）。键 `talk:18:seats=2`。先复现 GET/SET 丢失更新，再测 DECR、WATCH/MULTI/EXEC 冲突与重试，最后用 Lua「有余位才扣减」。

```bash
python3 lab/run-lab.py
```

结果写入 `lab/results.txt`。
