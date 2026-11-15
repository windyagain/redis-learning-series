# Redis 第 8 集｜旁路缓存

隔离 Redis 8.10.1（端口 20001）+ 本地 SQLite。读线程缓存未命中后从库读到 `free` 并暂停；写线程提交 `booked` 并 `DEL` 缓存；恢复读线程，把手里的 `free` 回填。第二轮用版本水位 Lua 拒绝旧回填。

- [实验环境和运行步骤](lab/README.md)
- [实验输出](lab/results.txt)
