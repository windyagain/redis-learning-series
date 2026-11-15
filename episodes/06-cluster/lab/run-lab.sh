#!/usr/bin/env bash
# 第 6 集：Redis Cluster · 渲染任务元数据槽迁移
# 隔离：临时目录、独立端口 18001–18004，三主 + 一个空主。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/lab/results.txt"
TMP="$(mktemp -d /tmp/redis06.XXXXXX)"
PORTS=(18001 18002 18003 18004)
STATE_KEY='render:{job42}:state'
OWNER_KEY='render:{job42}:owner'
OTHER_KEY='render:job99:state'

pids=()
cleanup() {
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
  wait 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

r() { redis-cli -p "$1" "${@:2}"; }
raw() { redis-cli --raw -p "$1" "${@:2}"; }
swait() {
  local n=0
  until redis-cli -p "$1" PING 2>/dev/null | grep -q PONG; do
    sleep 0.05
    n=$((n + 1))
    [[ $n -lt 160 ]] || return 1
  done
}

{
  echo "Redis $(redis-server --version)"
  echo "lab tmp $TMP"
} | tee "$OUT"

for i in 0 1 2 3; do
  port="${PORTS[$i]}"
  mkdir -p "$TMP/n$port"
  cat >"$TMP/n$port/redis.conf" <<EOF
port $port
bind 127.0.0.1
protected-mode no
dir $TMP/n$port
daemonize no
save ""
appendonly no
cluster-enabled yes
cluster-config-file nodes-$port.conf
cluster-node-timeout 5000
cluster-announce-ip 127.0.0.1
EOF
  redis-server "$TMP/n$port/redis.conf" >"$TMP/n$port.log" 2>&1 & pids+=($!)
  swait "$port"
done

redis-cli --cluster create 127.0.0.1:18001 127.0.0.1:18002 127.0.0.1:18003 --cluster-replicas 0 --cluster-yes >/tmp/redis06-create.log 2>&1
sleep 1

ok=0
for _ in $(seq 1 50); do
  if r 18001 CLUSTER INFO 2>/dev/null | grep -q 'cluster_state:ok'; then ok=1; break; fi
  sleep 0.1
done
[[ $ok -eq 1 ]] || { echo "FAIL: cluster not ok"; cat /tmp/redis06-create.log; exit 1; }

id_of() { r "$1" CLUSTER MYID | tr -d '\r'; }
ID1="$(id_of 18001)"
ID2="$(id_of 18002)"
ID3="$(id_of 18003)"

owner_port_of_slot() {
  local slot=$1 line
  line="$(r 18001 CLUSTER NODES | awk -v s="$slot" '
    {
      for (i=9;i<=NF;i++) {
        rng=$i
        gsub(/\[.*\]/,"",rng)
        n=split(rng,a,"-")
        if (n==1 && a[1]==s) { print $2; exit }
        if (n==2 && a[1]+0<=s && s<=a[2]+0) { print $2; exit }
      }
    }')"
  echo "${line##*:}" | cut -d@ -f1
}

{
  echo
  echo "[topology]"
  echo "masters 127.0.0.1:18001 18002 18003 (empty 18004 later)"
  echo "node-id 18001 $ID1"
  echo "node-id 18002 $ID2"
  echo "node-id 18003 $ID3"
  echo
  echo "[write case keys]"
  printf 'SET %s queued -> ' "$STATE_KEY"
  r 18001 -c SET "$STATE_KEY" queued
  printf 'SET %s alice -> ' "$OWNER_KEY"
  r 18001 -c SET "$OWNER_KEY" alice
  echo
  echo "[slots]"
  printf 'CLUSTER KEYSLOT %s -> ' "$STATE_KEY"
  SLOT="$(raw 18001 CLUSTER KEYSLOT "$STATE_KEY")"
  echo "$SLOT"
  printf 'CLUSTER KEYSLOT %s -> ' "$OWNER_KEY"
  echo "$(raw 18001 CLUSTER KEYSLOT "$OWNER_KEY")"
  printf 'CLUSTER KEYSLOT %s -> ' "$OTHER_KEY"
  OTHER_SLOT="$(raw 18001 CLUSTER KEYSLOT "$OTHER_KEY")"
  echo "$OTHER_SLOT"
  SRC_PORT="$(owner_port_of_slot "$SLOT")"
  echo "slot $SLOT owner port $SRC_PORT"
  echo
  echo "[nodes slot map before add]"
  r 18001 CLUSTER NODES | awk '{
    split($2,a,"@"); printf "%s %s", a[1], $3
    for (i=9;i<=NF;i++) printf " %s", $i
    print ""
  }'
} >>"$OUT"

# 加空主节点，等到它拿到完整槽图（cluster_state:ok）再迁移
redis-cli --cluster add-node 127.0.0.1:18004 127.0.0.1:18001 >/tmp/redis06-add.log 2>&1
ID4=""
for _ in $(seq 1 80); do
  if r 18004 CLUSTER INFO 2>/dev/null | grep -q 'cluster_state:ok'; then
    ID4="$(id_of 18004)"
    break
  fi
  sleep 0.15
done
[[ -n "$ID4" ]] || { echo "FAIL: new node never became ok"; cat /tmp/redis06-add.log; r 18004 CLUSTER INFO || true; exit 1; }
SRC_ID="$(id_of "$SRC_PORT")"

{
  echo
  echo "[add empty master]"
  echo "add-node 127.0.0.1:18004"
  echo "node-id 18004 $ID4"
  printf 'CLUSTER KEYSLOT still %s owner port %s\n' "$SLOT" "$(owner_port_of_slot "$SLOT")"
  printf 'DBSIZE on empty 18004 -> '
  r 18004 DBSIZE
  printf 'DBSIZE on source %s -> ' "$SRC_PORT"
  r "$SRC_PORT" DBSIZE
  echo
  echo "[read before migrate]"
  printf 'GET %s on source %s -> ' "$STATE_KEY" "$SRC_PORT"
  r "$SRC_PORT" GET "$STATE_KEY"
  printf 'GET %s on empty 18004 -> ' "$STATE_KEY"
  r 18004 GET "$STATE_KEY" || true
} >>"$OUT"

# 迁移：MIGRATING / IMPORTING / MIGRATE / ASK 窗口 / NODE
{
  echo
  echo "[migrate slot $SLOT $SRC_PORT -> 18004]"
  printf 'SETSLOT %s MIGRATING %s on %s -> ' "$SLOT" "$ID4" "$SRC_PORT"
  r "$SRC_PORT" CLUSTER SETSLOT "$SLOT" MIGRATING "$ID4"
  printf 'SETSLOT %s IMPORTING %s on 18004 -> ' "$SLOT" "$SRC_ID"
  r 18004 CLUSTER SETSLOT "$SLOT" IMPORTING "$SRC_ID"
  printf 'after SETSLOT flags: DBSIZE %s -> ' "$SRC_PORT"
  r "$SRC_PORT" DBSIZE
  printf 'after SETSLOT flags: DBSIZE 18004 -> '
  r 18004 DBSIZE
  printf 'MIGRATE 127.0.0.1 18004 %s 0 5000 -> ' "$STATE_KEY"
  r "$SRC_PORT" MIGRATE 127.0.0.1 18004 "$STATE_KEY" 0 5000
  printf 'after state MIGRATE: DBSIZE %s -> ' "$SRC_PORT"
  r "$SRC_PORT" DBSIZE
  printf 'after state MIGRATE: DBSIZE 18004 -> '
  r 18004 DBSIZE
  printf 'MIGRATE 127.0.0.1 18004 %s 0 5000 -> ' "$OWNER_KEY"
  r "$SRC_PORT" MIGRATE 127.0.0.1 18004 "$OWNER_KEY" 0 5000
  printf 'after owner MIGRATE: DBSIZE %s -> ' "$SRC_PORT"
  r "$SRC_PORT" DBSIZE
  printf 'after owner MIGRATE: DBSIZE 18004 -> '
  r 18004 DBSIZE
  echo
  echo "[ASK window: key gone from source, slot not committed]"
  printf 'GET %s on source %s -> ' "$STATE_KEY" "$SRC_PORT"
  r "$SRC_PORT" GET "$STATE_KEY" || true
  printf 'GET %s on dest 18004 (no ASKING) -> ' "$STATE_KEY"
  r 18004 GET "$STATE_KEY" || true
  printf 'same connection ASKING then GET %s on dest 18004 -> ' "$STATE_KEY"
  printf 'ASKING\nGET %s\n' "$STATE_KEY" | redis-cli -p 18004 | paste -sd' ' -
  echo
  echo "[commit slot ownership]"
  printf 'SETSLOT %s NODE %s on 18004 -> ' "$SLOT" "$ID4"
  r 18004 CLUSTER SETSLOT "$SLOT" NODE "$ID4"
  printf 'SETSLOT %s NODE %s on %s -> ' "$SLOT" "$ID4" "$SRC_PORT"
  r "$SRC_PORT" CLUSTER SETSLOT "$SLOT" NODE "$ID4"
  for p in 18001 18002 18003 18004; do
    [[ "$p" == "$SRC_PORT" || "$p" == "18004" ]] && continue
    r "$p" CLUSTER SETSLOT "$SLOT" NODE "$ID4" >/dev/null
  done
  echo "all nodes updated"
  echo
  echo "[MOVED after commit]"
  printf 'GET %s on old owner %s -> ' "$STATE_KEY" "$SRC_PORT"
  r "$SRC_PORT" GET "$STATE_KEY" || true
  printf 'GET %s via redis-cli -c 18001 -> ' "$STATE_KEY"
  r 18001 -c GET "$STATE_KEY"
  printf 'GET %s on new owner 18004 -> ' "$STATE_KEY"
  r 18004 GET "$STATE_KEY"
  printf 'GET %s on new owner 18004 -> ' "$OWNER_KEY"
  r 18004 GET "$OWNER_KEY"
  echo "slot $SLOT owner port now $(owner_port_of_slot "$SLOT")"
  echo
  echo "[hash tag / multi-key]"
  printf 'MGET same-slot %s %s on 18004 -> ' "$STATE_KEY" "$OWNER_KEY"
  r 18004 MGET "$STATE_KEY" "$OWNER_KEY" | paste -sd' ' -
  echo
  printf 'SET %s queued via -c -> ' "$OTHER_KEY"
  r 18001 -c SET "$OTHER_KEY" queued
  printf 'MGET cross-slot %s %s on 18004 -> ' "$STATE_KEY" "$OTHER_KEY"
  r 18004 MGET "$STATE_KEY" "$OTHER_KEY" || true
} >>"$OUT"

echo "OK results -> $OUT"
cat "$OUT"
