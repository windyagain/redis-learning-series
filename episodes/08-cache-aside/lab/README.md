# 第 08 集实验 · 旁路缓存旧值回填

隔离 Redis 8.10.1（端口 20001）+ 本地 SQLite。读线程缓存未命中后从库读到 `free` 并暂停；写线程提交 `booked` 并 `DEL` 缓存；恢复读线程，把手里的 `free` 回填。第二轮用版本水位 Lua 拒绝旧回填。

```bash
python3 lab/run-lab.py
```

结果写入 `lab/results.txt`。屏障只为稳定复现这一种交错。
