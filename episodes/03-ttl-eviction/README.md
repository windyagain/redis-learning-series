# 第 03 集 · TTL 与淘汰

[观看配套成片](redis-03-ttl-eviction.mp4) · [实验与复现步骤](lab/README.md)

临时预览缓存带 TTL，面板设置键在实验中没有 TTL。到期由键的时间决定，Redis 可以在访问时发现，也可以主动清理。实验用 expired_keys 观察过期。

maxmemory 是 Redis 的内存上限配置。allkeys-random 可以从所有键挑选，volatile-random 的候选只有设了过期时间的键。预览缓存还剩很久也可以被逐出。noeviction 下需要增加内存的写入可能返回 OOM。

比较 INFO stats 的 expired_keys 与 evicted_keys，可以判断本轮消失的键是到期还是内存淘汰。复跑随机策略时，具体被选中的键会变化。
