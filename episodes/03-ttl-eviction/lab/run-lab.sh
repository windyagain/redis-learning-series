#!/usr/bin/env bash
# 第 03 集实验：「调试预览工作台」的短期预览键（有 TTL）与长期设置键（无 TTL）共存。
#   实验一：自然过期。TTL / GET / INFO stats expired_keys，分清「访问时发现」与「后台主动过期」。
#   实验二：maxmemory 压力。TTL 远未到期时写满上限，对比 allkeys-lru、volatile-lru 的候选范围，再看 noeviction 写入 OOM。
# 隔离方式：每段都启动一个全新 Redis，只开 Unix socket（--port 0，不监听任何 TCP 端口），
# 数据目录在 mktemp -d 下，不落盘；结束时 shutdown nosave 并删除目录。不连接任何已有实例。
# 用法：bash lab/run-lab.sh [轮数，默认 3] > lab/results/run-1.txt
set -euo pipefail

ROUNDS="${1:-3}"
WORK="$(mktemp -d -t redis-ep03)"
SOCK="$WORK/redis.sock"
CLI=(redis-cli -s "$SOCK")
cleanup() { "${CLI[@]}" shutdown nosave >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT

start() {
  redis-server --port 0 --unixsocket "$SOCK" --unixsocketperm 700 \
    --save "" --appendonly no --dir "$WORK" --daemonize yes \
    --enable-debug-command local --logfile "$WORK/redis.log" "$@" >/dev/null
  for _ in $(seq 50); do "${CLI[@]}" ping >/dev/null 2>&1 && return; sleep 0.1; done
  echo "redis 未能启动" >&2; exit 1
}
stop() { "${CLI[@]}" shutdown nosave >/dev/null 2>&1 || true; sleep 0.3; }
r() { "${CLI[@]}" "$@" | tr -d '\r'; }
stat() { r info stats | awk -F: -v k="$1" '$1==k{print $2}'; }
mem() { r info memory | awk -F: -v k="$1" '$1==k{print $2}'; }
cnt() { r --scan --pattern "$1" | sort -u | wc -l | tr -d ' '; }   # SCAN 可能重复返回同一个键，去重；它也会跳过逻辑上已过期的键
# 1 KB 的值，内容确定
VAL="$(printf 'x%.0s' $(seq 1 1024))"

# 演示数据：20 个长期设置键（无 TTL）+ N 个短期预览键（TTL 3600 秒）
load_workbench() {
  local n_preview="$1"
  for i in $(seq -w 1 20); do echo "SET settings:panel:$i $VAL"; done | "${CLI[@]}" >/dev/null
  if (( n_preview > 0 )); then
    for i in $(seq -w 1 "$n_preview"); do echo "SET preview:old:$i $VAL EX 3600"; done | "${CLI[@]}" >/dev/null
  fi
}
# 预热：Redis 第一次执行某个命令时会为它分配一份延迟统计（latency-tracking 默认开启，每种命令约 24 KB），
# 和数据无关。先把后面要用的命令各跑一次再量 used_memory，免得这部分吃掉实测的余量。
warm() {
  { echo "SET warm:k v EX 100"; echo "SET warm:k2 v"; echo "GET warm:k"; echo "TTL warm:k"; echo "STRLEN warm:k"; echo "DBSIZE"
    echo "SCAN 0 MATCH x"; echo "CONFIG SET maxmemory 0"; echo "CONFIG GET maxmemory"; echo "INFO stats"; echo "INFO memory"
    echo "DEL warm:k warm:k2"; } | "${CLI[@]}" >/dev/null
}

echo "== 环境"
start
r info server | grep -E '^(redis_version|redis_mode|os|arch_bits)'
echo "mem_allocator:$(mem mem_allocator)"
for k in maxmemory maxmemory-policy maxmemory-samples hz save appendonly; do echo "$k:$(r config get "$k" | tail -1)"; done
echo "hw.memsize(本机物理内存):$(sysctl -n hw.memsize 2>/dev/null || echo unknown)"
echo "listening_tcp_port:$(r config get port | tail -1)"
stop

# ---------------- 实验一：自然过期 ----------------
echo "== 实验一 · A 访问时发现（先关掉后台主动过期，只留访问路径）"
start
r debug set-active-expire 0 >/dev/null
r set settings:theme dark >/dev/null
r set preview:frame:1 png-bytes PX 1500 >/dev/null
echo "A.TTL(settings:theme):$(r ttl settings:theme)"
echo "A.PTTL(preview:frame:1) 刚写入:$(r pttl preview:frame:1)"
sleep 2
echo "A.等 2 s 后 DBSIZE:$(r dbsize)   expired_keys:$(stat expired_keys)"
echo "A.GET preview:frame:1:'$(r get preview:frame:1)'"
echo "A.GET 之后 DBSIZE:$(r dbsize)   expired_keys:$(stat expired_keys)"
echo "A.TTL(preview:frame:1):$(r ttl preview:frame:1)   TTL(settings:theme):$(r ttl settings:theme)"
stop

echo "== 实验一 · B 后台主动过期（不访问这些键）"
start
r set settings:theme dark >/dev/null
for i in $(seq -w 1 100); do echo "SET preview:frame:$i png-bytes PX 1500"; done | "${CLI[@]}" >/dev/null
echo "B.写入后 DBSIZE:$(r dbsize)   expired_keys:$(stat expired_keys)"
sleep 3
echo "B.等 3 s，期间没有任何命令碰这些键 · DBSIZE:$(r dbsize)   expired_keys:$(stat expired_keys)"
echo "B.settings:theme:'$(r get settings:theme)'   TTL:$(r ttl settings:theme)"
stop

# ---------------- 实验二：maxmemory 压力 ----------------
# 阈值按实例实测：预热、装好工作台数据（20 个设置键 + 200 个预览键，各 1 KB）后读 used_memory，
# maxmemory = used_memory + 64 KB；再写 120 个新预览键（约 130 KB，TTL 3600 秒），一定会越过上限。
# 用 *-random 策略：挑键方式都是随机，只有「候选范围」不同，便于对比。LRU/LFU 只是在同一个范围里换一种挑法。
pressure() {
  local policy="$1" tag="$2"
  start --maxmemory-policy "$policy"
  warm
  load_workbench 200
  local used limit; used=$(mem used_memory); limit=$((used + 65536))
  r config set maxmemory "$limit" >/dev/null
  echo "$tag.policy:$policy  used_memory_装载后:$used  maxmemory(实测+64KB):$limit"
  local before_ttl; before_ttl=$(r ttl preview:old:001)
  local ok=0 oom=0 first_err="" first_fail=""
  for i in $(seq -w 1 120); do
    out=$(r set "preview:new:$i" "$VAL" EX 3600 2>&1 || true)
    if [[ "$out" == OK ]]; then ok=$((ok + 1)); else oom=$((oom + 1)); [[ -z "$first_err" ]] && { first_err="$out"; first_fail="preview:new:$i"; }; fi
  done
  # 先撤掉上限再清点：否则清点时新建的客户端连接本身也占内存，可能再触发几次逐出，数字对不上
  local used_end; used_end=$(mem used_memory)
  r config set maxmemory 0 >/dev/null
  echo "$tag.写入前 TTL(preview:old:001):$before_ttl"
  echo "$tag.新写入 OK:$ok  失败:$oom  首个失败:${first_fail:-无}  错误:${first_err:-无}"
  echo "$tag.expired_keys:$(stat expired_keys)  evicted_keys:$(stat evicted_keys)"
  echo "$tag.剩余 settings:*(共20):$(cnt 'settings:*')  preview:old:*(共200):$(cnt 'preview:old:*')  preview:new:*:$(cnt 'preview:new:*')"
  local gone=""; for i in $(seq -w 1 20); do if [[ "$(r exists settings:panel:$i)" == 0 ]]; then gone="$gone $i"; fi; done
  echo "$tag.被逐出的 settings:panel 编号:${gone:- 无}"
  echo "$tag.写完时 used_memory:$used_end  maxmemory:${limit}（清点前已改回 0）"
  echo "$tag.GET settings:panel:01 读到长度:$(r strlen settings:panel:01)"
  stop
}

for n in $(seq "$ROUNDS"); do
  echo "== 实验二 · 第 $n 轮"
  pressure allkeys-random  "C$n.allkeys"
  pressure volatile-random "C$n.volatile"
  pressure noeviction      "C$n.noevict"
done

# volatile 策略下，可逐出的键用完以后，写入同样会被拒绝
echo "== 实验二 · D volatile-random 下没有带 TTL 的键"
start --maxmemory-policy volatile-random
warm
load_workbench 0
used=$(mem used_memory); r config set maxmemory $((used + 65536)) >/dev/null
ok=0; err=""
for i in $(seq -w 1 200); do
  out=$(r set "settings:extra:$i" "$VAL" 2>&1 || true)
  if [[ "$out" == OK ]]; then ok=$((ok + 1)); elif [[ -z "$err" ]]; then err="$out"; fi
done
echo "D.写无 TTL 设置键 OK:$ok  首个错误:${err:-无}  evicted_keys:$(stat evicted_keys)"
echo "D.GET settings:panel:01 长度:$(r strlen settings:panel:01)（读照常）"
stop
