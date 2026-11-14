# 第 04 集 · 持久化

[观看配套成片](redis-04-persistence-v2.mp4) · [实验与复现步骤](lab/README.md)

三个展品各用一个键记录一张票。两轮都收到三个 SET 的 OK，强制结束进程前 DBSIZE 都是 3。用同一时间轴对照写入、快照和重启。

RDB 组在第 2 笔后执行 SAVE，重启恢复前两笔。AOF 组使用 appendfsync always，重启恢复三笔。SET 的 OK 对应写入成功，SAVE 的 OK 对应快照完成。恢复要结合持久化配置和故障时刻判断。

实验使用 kill -9 强制结束进程，操作系统继续运行。断电时系统缓存和存储设备也影响恢复。always、everysec 和 no 是同步频率选择。AOF 重写根据当前状态生成更紧凑的恢复文件，并保留重写期间的新写入。
