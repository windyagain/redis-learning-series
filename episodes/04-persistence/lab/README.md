# 第 4 集实验：进程退出后，快照和 AOF 各恢复到哪一笔

学习目标：收到 OK 只说明命令已经执行。重启能回到哪里，要看最后一次成功的快照，或 AOF 最后一次同步。本实验只覆盖「杀掉 Redis 进程、操作系统仍在」这一种退出。

环境：本机 Redis 8.10.1（`redis-server --version` 与 `lab/results.txt` 第一行）。脚本 `run-lab.sh` 用 `mktemp` 建临时目录，`--port 0` 只监听这个目录里的 Unix socket，不连接任何已经在跑的实例。结束时清理目录。

两条路径都是：写入三张展馆票 `exhibit:vote:01`、`02`、`03`，值都是 `yes`，然后 `kill -KILL`，再启动同一个目录，看 `KEYS exhibit:vote:*`。

- RDB：`--save "" --appendonly no`。在 02 之后执行同步 `SAVE`，然后再写 03。预期恢复 01 和 02。03 在快照之后，只存在于内存。
- AOF：`--appendonly yes --appendfsync always`。三笔都写完再杀进程。预期三笔都在。`always` 只是这一轮的配置。

`everysec`、`no` 和 AOF 重写没有在这轮实跑。重写的画面是机制说明：按当前数据压缩恢复所需的历史操作，并继续记录新写入，用来控制文件大小。

复查：

```bash
bash lab/run-lab.sh
```

预期与 `lab/results.txt` 一致。不要把这两轮的恢复笔数说成断电之后的保证。
