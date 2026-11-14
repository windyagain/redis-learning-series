#!/usr/bin/env bash
# 第 02 集实验：500 条完全相同的训练徽章记录，独立 String 键 vs 5 个各 100 字段的 Hash。
# 每个场景启动一个全新的、只监听 127.0.0.1、不落盘的临时 Redis，测完即关，不碰任何已有实例。
# 用法：bash lab/run-lab.sh [轮数，默认 3] > lab/results/run-<日期>.txt
set -euo pipefail

PORT="${LAB_PORT:-6402}"
ROUNDS="${1:-3}"
CLI=(redis-cli -h 127.0.0.1 -p "$PORT")
WORK="$(mktemp -d)"
trap 'redis-cli -h 127.0.0.1 -p "$PORT" shutdown nosave >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT

if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
  echo "端口 $PORT 已被占用，换一个 LAB_PORT" >&2
  exit 1
fi

start() {
  redis-server --port "$PORT" --bind 127.0.0.1 --protected-mode yes \
    --save "" --appendonly no --dir "$WORK" --daemonize yes \
    --logfile "$WORK/redis.log" >/dev/null
  for _ in $(seq 50); do "${CLI[@]}" ping >/dev/null 2>&1 && return; sleep 0.1; done
  echo "redis 未能启动" >&2
  exit 1
}
# 预热：每种命令第一次执行时，Redis 会为它分配一份延迟统计（latency-tracking 默认开启，约 24 KB/命令），
# 这和数据无关。先把实验要用的命令各跑一次，再取基线，避免把这部分算进“写入后增长”。
warm() {
  {
    echo "SET warm:s x"; echo "HSET warm:h f x"; echo "MEMORY USAGE warm:s SAMPLES 0"; echo "OBJECT ENCODING warm:s"
    echo "HLEN warm:h"; echo "HSTRLEN warm:h f"; echo "DBSIZE"; echo "DEL warm:s warm:h"; echo "INFO memory"; echo "MEMORY STATS"
  } | "${CLI[@]}" >/dev/null
}
mainht() { "${CLI[@]}" memory stats | awk 'f{gsub("\r","");print;exit} /overhead.hashtable.main/{f=1}'; }
stop() { "${CLI[@]}" shutdown nosave >/dev/null 2>&1 || true; sleep 0.3; }
used() { "${CLI[@]}" info memory | awk -F: '/^used_memory:/{gsub("\r","");print $2}'; }
id() { printf 'u%04d' "$1"; }

VALUE="passed"

# ---- 环境 ----
start
echo "== 环境"
"${CLI[@]}" info server | grep -E '^(redis_version|redis_mode|os|arch_bits)' | tr -d '\r'
"${CLI[@]}" info memory | grep -E '^mem_allocator' | tr -d '\r'
for k in hash-max-listpack-entries hash-max-listpack-value latency-tracking save appendonly; do
  echo "$k:$("${CLI[@]}" config get "$k" | tail -1)"
done
echo "value:\"$VALUE\" (${#VALUE} 字节)"
stop

for r in $(seq "$ROUNDS"); do
  echo "== 第 $r 轮"

  # ---- 场景 A：500 个独立 String 键 ----
  start; warm
  base=$(used)
  for i in $(seq 1 500); do echo "SET badge:$(id "$i") $VALUE"; done | "${CLI[@]}" >/dev/null
  after=$(used)
  sum=0
  for i in $(seq 1 500); do echo "MEMORY USAGE badge:$(id "$i") SAMPLES 0"; done | "${CLI[@]}" > "$WORK/a.txt"
  while read -r n; do sum=$((sum + n)); done < "$WORK/a.txt"
  echo "A.dbsize:$("${CLI[@]}" dbsize)"
  echo "A.encoding(badge:u0001):$("${CLI[@]}" object encoding badge:u0001)"
  echo "A.memory_usage(badge:u0001):$("${CLI[@]}" memory usage badge:u0001 samples 0)"
  echo "A.memory_usage_min_max:$(sort -n "$WORK/a.txt" | head -1)/$(sort -n "$WORK/a.txt" | tail -1)"
  echo "A.memory_usage_sum_500:$sum"
  echo "A.used_memory_before:$base"
  echo "A.used_memory_after:$after"
  echo "A.used_memory_delta:$((after - base))"
  echo "A.overhead.hashtable.main:$(mainht)"
  stop

  # ---- 场景 B：5 个 Hash，各 100 个字段（字段名就是原来的用户编号）----
  start; warm
  base=$(used)
  for g in 1 2 3 4 5; do
    for j in $(seq 1 100); do
      i=$(( (g - 1) * 100 + j ))
      echo "HSET badges:g$g $(id "$i") $VALUE"
    done
  done | "${CLI[@]}" >/dev/null
  after=$(used)
  sum=0
  for g in 1 2 3 4 5; do
    n=$("${CLI[@]}" memory usage "badges:g$g" samples 0)
    echo "B.memory_usage(badges:g$g):$n"
    sum=$((sum + n))
  done
  echo "B.dbsize:$("${CLI[@]}" dbsize)"
  echo "B.hlen(badges:g1):$("${CLI[@]}" hlen badges:g1)"
  echo "B.encoding(badges:g1):$("${CLI[@]}" object encoding badges:g1)"
  echo "B.memory_usage_sum_5:$sum"
  echo "B.used_memory_before:$base"
  echo "B.used_memory_after:$after"
  echo "B.used_memory_delta:$((after - base))"
  echo "B.overhead.hashtable.main:$(mainht)"
  echo "B.memory_usage_default_samples(badges:g1):$("${CLI[@]}" memory usage badges:g1)"

  # ---- 场景 C：同样 100 个字段，只把 1 个字段值改成 64 / 65 字节 ----
  for len in 64 65; do
    k="edge:v$len"
    for j in $(seq 1 100); do echo "HSET $k $(id "$j") $VALUE"; done | "${CLI[@]}" >/dev/null
    long=$(printf 'p%.0s' $(seq 1 "$len"))
    "${CLI[@]}" hset "$k" u0100 "$long" >/dev/null
    echo "C.$k.strlen(u0100):$("${CLI[@]}" hstrlen "$k" u0100)"
    echo "C.$k.encoding:$("${CLI[@]}" object encoding "$k")"
    echo "C.$k.memory_usage:$("${CLI[@]}" memory usage "$k" samples 0)"
  done
  # 改回短值，编码不会自动降级
  "${CLI[@]}" hset edge:v65 u0100 "$VALUE" >/dev/null
  echo "C.edge:v65.after_shrink.encoding:$("${CLI[@]}" object encoding edge:v65)"

  # ---- 场景 D：过期粒度 ----
  "${CLI[@]}" expire badges:g1 3600 >/dev/null
  echo "D.ttl(badges:g1 整个 Hash):$("${CLI[@]}" ttl badges:g1)"
  if out=$("${CLI[@]}" hexpire badges:g2 3600 FIELDS 1 u0101 2>&1); then
    echo "D.hexpire(badges:g2 u0101):$(echo "$out" | tr '\n' ' ')"
    echo "D.httl(badges:g2 u0101):$("${CLI[@]}" httl badges:g2 FIELDS 1 u0101 | tr '\n' ' ')"
    echo "D.encoding(badges:g2 带字段 TTL):$("${CLI[@]}" object encoding badges:g2)"
  else
    echo "D.hexpire:不支持（$out）"
  fi
  stop
done
