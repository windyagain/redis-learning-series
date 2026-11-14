# Redis 第 05 集 · 复制与哨兵实验

共享画板键 `board:line:01|02|03`，本机主从 + 三个 Sentinel（`board-master`，quorum 2）。

## 运行

```bash
./lab/run-lab.sh
```

输出写入 `lab/results.txt`（视频旁白与画面只引用该文件中的实测值）。

## 拓扑

| 角色 | 地址 |
|------|------|
| 主节点 | `127.0.0.1:17001` |
| 副本 | `127.0.0.1:17002` |
| Sentinel | `27001`–`27003` |

Redis **8.10.1**，临时目录，脚本结束自动清理进程。

## 流程摘要

1. **蓝线已复制**：`SET board:line:01 blue` → OK，`WAIT 1 1000` → 1，主副 GET 均为 `blue`。
2. **断复制**：副本 `REPLICAOF NO ONE` → OK；主节点 `connected_slaves` → 0；副本 `role` → master。
3. **红线未复制**：`SET board:line:02 red` → OK，`WAIT 1 500` → 0；主有 `red`，副本 `(nil)`。
4. **Failover**：停旧主后 `SENTINEL get-master-addr-by-name board-master` → `127.0.0.1` `17002`。
5. **切换后**：`line:01` blue，`line:02` nil，`SET line:03 green` → OK。