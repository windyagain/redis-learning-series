# 第 06 集实验：把一个槽从 18003 迁到新加入的空主节点 18004

学习目标：看懂「节点加进集群」和「槽归它管」是两步。新主节点刚加入时没有槽，键还留在旧主人那里；要用 `CLUSTER SETSLOT` 标记迁移、`MIGRATE` 搬键、`CLUSTER SETSLOT … NODE` 提交归属，键才真正归新节点。并会区分迁移中的 `ASK` 和提交后的 `MOVED`。

## 运行

```bash
bash lab/run-lab.sh
```

结果覆盖写入 `lab/results.txt`，同时打印到终端。本目录里的 `results.txt` 是视频引用的那一次输出。

需要本机 `redis-server` 和 `redis-cli`（实测 8.10.1，支持 Cluster）。不需要 Docker。

## 隔离与清理

- 4 个节点都用固定端口 18001–18004，只绑定 `127.0.0.1`，配置写在 `mktemp -d /tmp/redis06.XXXXXX` 生成的临时目录里，`save ""`、`appendonly no`，不落盘。
- 脚本只结束自己启动的进程，并删除临时目录。不连接其他已有实例。
- 运行前确认 18001–18004 没被占用，脚本本身不检查端口冲突。
- `redis-cli --cluster create` 和 `add-node` 的日志写在 `/tmp/redis06-create.log`、`/tmp/redis06-add.log`，脚本退出后不会自动删除，可以手动清掉。

## 步骤

| 步骤 | 命令 | 本次实测 |
| --- | --- | --- |
| 1 建三主集群，无副本 | `redis-cli --cluster create … --cluster-replicas 0` | 0–5460 → 18001，5461–10922 → 18002，10923–16383 → 18003 |
| 2 写案例键 | `redis-cli -c SET render:{job42}:state queued`、`… owner alice` | 两次 OK |
| 3 算槽 | `CLUSTER KEYSLOT` | 两个 `{job42}` 键都是 14341，`render:job99:state` 是 6024；14341 属于 18003 |
| 4 加空主节点 | `redis-cli --cluster add-node 127.0.0.1:18004 127.0.0.1:18001`；两端 `DBSIZE` | 槽号仍是 14341，主人仍是 18003；`DBSIZE` 18004 为 0，18003 为 2 |
| 5 迁移前读 | 18003 上 `GET`；18004 上 `GET` | `queued`；`MOVED 14341 127.0.0.1:18003` |
| 6 标记迁移 | 18003：`CLUSTER SETSLOT 14341 MIGRATING <18004 ID>`；18004：`CLUSTER SETSLOT 14341 IMPORTING <18003 ID>` | 都是 OK；`DBSIZE` 仍是 18003 为 2、18004 为 0 |
| 7 搬键 | 18003：`MIGRATE 127.0.0.1 18004 <key> 0 5000`，两个键各一次，每次后看两端 `DBSIZE` | 都是 OK；键数（18003/18004）2/0 → 1/1 → 0/2 |
| 8 迁移窗口 | 18003 上 `GET`；18004 上直接 `GET`；18004 上同一条连接先 `ASKING` 再 `GET` | `ASK 14341 127.0.0.1:18004`；`MOVED 14341 127.0.0.1:18003`；`OK queued` |
| 9 提交归属 | 先在 18004、再在 18003、最后在其余节点执行 `CLUSTER SETSLOT 14341 NODE <18004 ID>` | OK |
| 10 提交后读 | 18003 上 `GET`；`redis-cli -c -p 18001 GET`；18004 上 `GET` 两个键 | `MOVED 14341 127.0.0.1:18004`；`queued`；`queued`、`alice` |
| 11 多键限制 | 18004 上同槽 `MGET`；跨 14341 与 6024 的 `MGET` | `queued alice`；`CROSSSLOT Keys in request don't hash to the same slot` |

## 读结果时注意

- 第 8 步里 `ASKING` 的输出是 `OK queued`：`OK` 是 ASKING 本身的回复，`queued` 才是 GET 的结果。ASKING 只对同一条连接上的下一条命令有效，脚本用管道把两条命令送进同一个 `redis-cli` 连接。
- 实验只迁了 14341 这一个槽里的两个键，没有用 `CLUSTER GETKEYSINSLOT` 循环搬完整个槽，也没有用 `redis-cli --cluster reshard`。这是为了让每一步都能看到。
- 零键由第 4 步的 `DBSIZE` 直接测得。零槽没有单独打印 18004 的槽列表，由 14341 的主人仍是 18003 和第 5 步的 `MOVED` 体现。想直接看，可以在第 4 步后加 `redis-cli -p 18004 CLUSTER NODES`。
- 第 6 步之后键数不变，说明 `SETSLOT MIGRATING / IMPORTING` 只改状态，不搬数据。真正搬键的是第 7 步的 `MIGRATE`。
- 节点 ID 每次运行都会变，结果文件里的 ID 只对那一次有效。
- 没有副本，也没有在迁移中途注入故障，所以不涉及迁移中的故障切换。
