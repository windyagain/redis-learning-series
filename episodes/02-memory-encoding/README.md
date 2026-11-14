# 第 02 集 · 数据结构与编码

[观看配套成片](redis-02-memory-encoding-v2.mp4) · [实验与复现步骤](lab/README.md)

一个逻辑库的键空间可以理解为键名到值的索引。键名用于定位值，值的类型决定命令能做什么，编码决定值在内存中怎么摆放。Hash 值内部还有一层字段到字段值的映射。

String 适合单个值，Hash 适合一组字段，List 表达顺序，Set 表达去重后的成员，Sorted Set 给成员附一个分数。Stream 可存追加事件，Bitmap 可做按位标记，HyperLogLog 可估算去重数量。

实验比较 500 个独立徽章键和 5 个各有 100 个字段的 Hash。用 OBJECT ENCODING 看内部编码，用 MEMORY USAGE 估算单键内存，用 INFO MEMORY 的 used_memory 前后差观察实例整体变化。二者的统计范围不同。短字段可用 listpack，跨过本实验的字段长度阈值后转为 hashtable，具体数值见实验。
