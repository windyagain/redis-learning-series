#!/usr/bin/env bash
# 第 5 集：共享画板 · 主从 + Sentinel（quorum 2）
# 隔离：临时目录、独立端口；复制链路用 master 上 CLIENT KILL TYPE master 断开，
# 等效于复制流中断，客户端与 Sentinel 仍可访问两端。主节点侧用 CLIENT KILL TYPE slave。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/lab/results.txt"
TMP="$(mktemp -d /tmp/redis05.XXXXXX)"
MASTER_PORT=17001
REPLICA_PORT=17002
SENT_PORTS=(27001 27002 27003)
MASTER_NAME="board-master"
QUORUM=2
FAILOVER_TIMEOUT=45

pids=()
cleanup() {
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
  wait 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

r() { redis-cli --raw -p "$1" "${@:2}"; }
swait() { local n=0; until r "$1" PING 2>/dev/null | grep -q PONG; do sleep 0.05; n=$((n+1)); [[ $n -lt 120 ]] || return 1; done; }

redis-server --version | tee "$OUT"

mkdir -p "$TMP/master" "$TMP/replica" "$TMP/sentinel"

cat >"$TMP/master/redis.conf" <<EOF
port $MASTER_PORT
bind 127.0.0.1
protected-mode no
dir $TMP/master
daemonize no
save ""
appendonly no
EOF

cat >"$TMP/replica/redis.conf" <<EOF
port $REPLICA_PORT
bind 127.0.0.1
protected-mode no
dir $TMP/replica
daemonize no
save ""
appendonly no
replicaof 127.0.0.1 $MASTER_PORT
EOF

redis-server "$TMP/master/redis.conf" >"$TMP/master.log" 2>&1 & pids+=($!)
swait "$MASTER_PORT"
redis-server "$TMP/replica/redis.conf" >"$TMP/replica.log" 2>&1 & pids+=($!)
swait "$REPLICA_PORT"

for i in 0 1 2; do
  sp="${SENT_PORTS[$i]}"
  mkdir -p "$TMP/sentinel-$i"
  cat >"$TMP/sentinel-$i.conf" <<EOF
port $sp
bind 127.0.0.1
dir $TMP/sentinel-$i
daemonize no
sentinel monitor $MASTER_NAME 127.0.0.1 $MASTER_PORT $QUORUM
sentinel down-after-milliseconds $MASTER_NAME 2000
sentinel failover-timeout $MASTER_NAME 10000
sentinel parallel-syncs $MASTER_NAME 1
EOF
  redis-sentinel "$TMP/sentinel-$i.conf" >"$TMP/sentinel-$i.log" 2>&1 & pids+=($!)
  swait "$sp"
done

sleep 1
wait_replica() {
  local n=0
  until [[ "$(r "$REPLICA_PORT" INFO replication | awk -F: '/^master_link_status:/{gsub(/\r/,"",$2); print $2; exit}')" == up ]]; do
    sleep 0.1
    n=$((n + 1))
    [[ $n -lt 120 ]] || return 1
  done
}
wait_key_on_replica() {
  local key=$1 val=$2 n=0
  until [[ "$(r "$REPLICA_PORT" GET "$key")" == "$val" ]]; do
    sleep 0.05
    n=$((n + 1))
    [[ $n -lt 80 ]] || return 1
  done
}
wait_replica
r "$MASTER_PORT" SET board:line:00 ping >/dev/null
wait_key_on_replica board:line:00 ping || { echo "FAIL: replication warm-up" >>"$OUT"; exit 1; }
r "$MASTER_PORT" DEL board:line:00 >/dev/null
{
  echo
  echo "[topology]"
  echo "master 127.0.0.1:$MASTER_PORT"
  echo "replica 127.0.0.1:$REPLICA_PORT"
  echo "sentinel ports ${SENT_PORTS[*]} quorum=$QUORUM"
  echo
  echo "[blue replicated]"
  printf 'SET board:line:01 blue -> '
  [[ "$(r "$MASTER_PORT" SET board:line:01 blue)" == OK ]]
  echo OK
  printf 'WAIT 1 1000 -> '
  w="$(r "$MASTER_PORT" WAIT 1 1000)"
  echo "$w"
  printf 'GET on master -> '
  echo "$(r "$MASTER_PORT" GET board:line:01)"
  printf 'GET on replica -> '
  rv="$(r "$REPLICA_PORT" GET board:line:01)"
  [[ -n "$rv" ]] && echo "$rv" || echo "(nil)"
  echo
  echo "[replication link cut]"
  # 副本脱离复制：保留已复制的蓝线，不再接收主节点新写入（等效复制链路中断）。
  printf 'REPLICAOF NO ONE on replica -> '
  [[ "$(r "$REPLICA_PORT" REPLICAOF NO ONE)" == OK ]] && echo OK || echo ERR
  slaves="$(r "$MASTER_PORT" INFO replication | awk -F: '/^connected_slaves:/{gsub(/\r/,"",$2); print $2; exit}')"
  printf 'connected_slaves after cut -> %s\n' "${slaves:-0}"
  printf 'INFO replication (replica) role -> '
  r "$REPLICA_PORT" INFO replication | awk -F: '/^role:/{gsub(/\r/,"",$2); print $2; exit}'
  echo
  echo "[red not replicated]"
  printf 'SET board:line:02 red -> '
  [[ "$(r "$MASTER_PORT" SET board:line:02 red)" == OK ]]
  echo OK
  printf 'WAIT 1 500 -> '
  wred="$(r "$MASTER_PORT" WAIT 1 500)"
  echo "$wred"
  printf 'GET on master -> '
  echo "$(r "$MASTER_PORT" GET board:line:02)"
  printf 'GET on replica -> '
  rep="$(r "$REPLICA_PORT" GET board:line:02)"
  [[ -z "$rep" ]] && echo "(nil)" || echo "$rep"
  [[ "$wred" == "0" && -z "$rep" ]] || { echo "FAIL: red replicated when it should not" >>"$OUT"; exit 1; }
  echo
  echo "[failover]"
  master_pid="${pids[0]}"
  kill -KILL "$master_pid" 2>/dev/null || true
  wait "$master_pid" 2>/dev/null || true
  pids=("${pids[@]:1}")
  new_master=""
  for ((t=0; t<FAILOVER_TIMEOUT*10; t++)); do
  if addr="$(redis-cli --raw -p "${SENT_PORTS[0]}" SENTINEL get-master-addr-by-name "$MASTER_NAME" 2>/dev/null)"; then
    port="$(echo "$addr" | sed -n '2p')"
    if [[ -n "$port" && "$port" != "$MASTER_PORT" ]]; then
      new_master="$port"
      break
    fi
  fi
    sleep 0.1
  done
  printf 'SENTINEL get-master-addr-by-name %s -> ' "$MASTER_NAME"
  redis-cli --raw -p "${SENT_PORTS[0]}" SENTINEL get-master-addr-by-name "$MASTER_NAME" | paste -sd' ' -
  echo
  [[ -n "$new_master" ]] || { echo "FAIL: no failover" >&2; exit 1; }
  printf 'ROLE on new master (%s) -> ' "$new_master"
  r "$new_master" ROLE | tr '\n' ' '; echo
  echo
  echo "[after switch]"
  printf 'GET board:line:01 -> '
  v1="$(r "$new_master" GET board:line:01)"
  [[ -n "$v1" ]] && echo "$v1" || echo "(nil)"
  printf 'GET board:line:02 -> '
  v="$(r "$new_master" GET board:line:02)"
  [[ -z "$v" ]] && echo "(nil)" || echo "$v"
  [[ -z "$v" ]] || { echo "WARN: red should be lost after switch" >>"$OUT"; }
  printf 'SET board:line:03=green -> '
  [[ "$(r "$new_master" SET board:line:03 green)" == OK ]]
  echo OK
  printf 'GET board:line:03 -> '
  echo "$(r "$new_master" GET board:line:03)"
} >>"$OUT"

echo "OK results -> $OUT"