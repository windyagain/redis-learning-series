# Redis 第 11 集｜分布式锁

隔离 Redis 8.10.1（端口 20004）+ 本地 SQLite。A 用 `SET NX PX 200` 拿到唯一值租约后暂停；到期后 B 拿新租约并写入 seq=2。再分别验证裸 DEL、比较删除、无条件写与单调序号拒绝。

- [实验环境和运行步骤](lab/README.md)
- [实验输出](lab/results.txt)
