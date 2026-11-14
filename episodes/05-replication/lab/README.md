# 第 05 集实验：异步复制窗口与 Sentinel 切换

```bash
python3 lab/run-lab.py      # 约 12 s；需要本机 redis-server / redis-sentinel（实测 8.10.1）和 python3
```

- 一主一副本加三个 Sentinel（quorum 2，down-after 1500 ms，failover-timeout 60000 ms），全部绑定 127.0.0.1，端口每次随机取空闲端口。临时目录用 `mktemp` 前缀 `redis05-kiro.`，脚本退出时只结束自己启动的进程、删掉自己的临时目录。没有用 Docker，也没有拉镜像。
- 只有副本到主节点的复制连接经过 `lab/tcp-proxy.py`。客户端和三个 Sentinel 都直连主节点和副本。对代理发 SIGKILL 就只断开复制，探测链路不受影响。
- failover-timeout 设长一些，是为了不让 Sentinel 在实验窗口里触发 `+fix-slave-config`。副本报告的主节点端口是代理端口，和 Sentinel 记的主地址不同，等待超过 failover-timeout 后 Sentinel 会把副本改成直连。脚本检查了副本在切换前仍指向代理端口，日志里也没有 `+fix-slave-config`。
- 21 项检查任意一项失败，脚本都会非零退出。输出：`results/results.txt`（最近一次）、`results/run-1.txt`、`results/run-2.txt`（视频引用的两轮），`results/checks.json`，`results/logs/`（主节点、副本、三个 Sentinel 的日志和最终配置）。
