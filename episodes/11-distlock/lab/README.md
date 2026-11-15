# 第 11 集实验 · 分布式锁

隔离 Redis 8.10.1（端口 20004）+ 本地 SQLite。A 用 `SET NX PX 200` 拿到唯一值租约后暂停；到期后 B 拿新租约并写入 seq=2。再分别验证裸 DEL、比较删除、无条件写与单调序号拒绝。

```bash
python3 lab/run-lab.py
```

结果写入 `lab/results.txt`。序号由实验控制器发放。
