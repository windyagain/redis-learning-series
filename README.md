# Redis 核心机制讲解

狂暴的大跑的 Redis 视频配套笔记。每集回答一个问题。看完视频后，可以回到同编号的文档复习机制、运行示例和检查自己的理解。

| 集数 | 主题 | 视频 | 文档 | 实验 |
| --- | --- | --- | --- | --- |
| 01 | 一条 SET 在 Redis 里经过了什么？ | [第 01 集视频](https://www.bilibili.com/video/BV1omWk6CErN/) | [学习笔记](episodes/01-set-journey/README.md) | — |
| 02 | 数据结构与编码：同样 500 条记录，为什么两种写法内存不同？ | [B 站主页](https://space.bilibili.com/397339089) | [学习笔记](episodes/02-memory-encoding/README.md) | [实验](episodes/02-memory-encoding/lab/README.md) |
| 03 | TTL 与淘汰：键到期和内存到上限，删的是同一批键吗？ | [B 站主页](https://space.bilibili.com/397339089) | [学习笔记](episodes/03-ttl-eviction/README.md) | [实验](episodes/03-ttl-eviction/lab/README.md) |
| 04 | 持久化：收到 OK 后进程突然停掉，重启能找回多少？ | [B 站主页](https://space.bilibili.com/397339089) | [学习笔记](episodes/04-persistence/README.md) | [实验](episodes/04-persistence/lab/README.md) |
| 05 | 复制与哨兵：主节点回了 OK，副本接手后这笔写入还在吗？ | [B 站主页](https://space.bilibili.com/397339089) | [学习笔记](episodes/05-replication/README.md) | [Cursor 版](episodes/05-replication/lab-cursor/README.md) · [Kiro 版](episodes/05-replication/lab/README.md) |
| 06 | Redis Cluster：新节点已上线，旧键为什么还要搬？ | [B 站主页](https://space.bilibili.com/397339089) | [学习笔记](episodes/06-cluster/README.md) | [实验](episodes/06-cluster/lab/README.md) |
| 07 | 延迟排查：一条慢命令为什么会拖慢别人的 GET？ | [B 站主页](https://space.bilibili.com/397339089) | [学习笔记](episodes/07-latency/README.md) | [实验](episodes/07-latency/lab/README.md) |
| 08 | 旁路缓存：数据库更新成功，旧值怎么又回到缓存？ | [B 站主页](https://space.bilibili.com/397339089) | [学习笔记](episodes/08-cache-aside/README.md) | [实验](episodes/08-cache-aside/lab/README.md) |
| 09 | 缓存击穿：一个热点键到期，数据库流量为什么会暴涨？ | [B 站主页](https://space.bilibili.com/397339089) | [学习笔记](episodes/09-cache-breakdown/README.md) | [实验](episodes/09-cache-breakdown/lab/README.md) |
| 10 | 原子操作：两次报名成功，为什么余位只少了一个？ | [B 站主页](https://space.bilibili.com/397339089) | [学习笔记](episodes/10-atomic/README.md) | [实验](episodes/10-atomic/lab/README.md) |
| 11 | 分布式锁：锁到期了，旧任务为什么还能覆盖新结果？ | [B 站主页](https://space.bilibili.com/397339089) | [学习笔记](episodes/11-distlock/README.md) | [实验](episodes/11-distlock/lab/README.md) |

[作者的 B 站主页](https://space.bilibili.com/397339089)

每集使用固定编号。视频发布后，在索引和单集笔记中补上对应的 B 站链接。笔记中的时间点以发布版为准。后续选题会根据实验和反馈调整。选题与范围见[系列路线图](ROADMAP.md)和[第 6–11 集制作计划](UPCOMING.md)。
