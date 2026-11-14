# 第 05 集 · 复制与哨兵

[Kiro 版成片](redis-05-replication-kiro-v2.mp4) · [实验与复现步骤](lab/README.md)

共享画板的一个键代表一条画线记录。蓝线先复制到副本。切断复制路径后，旧主写红线并返回 OK，副本仍读不到红线。同一连接上的 WAIT 返回 0，表示这次等待没有得到副本确认。

Sentinel（哨兵）监测节点并协调故障切换。旧主停掉后，哨兵提升副本并公布新的主地址。客户端重新查询地址、连接新主，再验证蓝线存在、红线缺失以及新的写入成功。

这次实测展示异步复制的丢写窗口。WAIT 可以等待副本确认，确认数量属于本次等待的结果。Kiro 和 Cursor 两版的命令与数据以各自实验记录为准。

[Cursor 版成片](redis-05-replication-cursor.mp4) · [Cursor 版实验](lab-cursor/README.md)
