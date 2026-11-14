#!/usr/bin/env bash
set -euo pipefail

tmp="$(mktemp -d /tmp/redis04.XXXXXX)"
pid=""
cleanup() {
  if [[ -n "$pid" ]]; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

r() { redis-cli --raw -s "$tmp/redis.sock" "$@"; }
start() {
  redis-server --port 0 --unixsocket "$tmp/redis.sock" --dir "$tmp/$mode" \
    --save "" --appendonly "$aof" --appendfsync always >"$tmp/redis.log" 2>&1 &
  pid=$!
  for ((i=0; i<100; i++)); do
    if [[ "$(r PING 2>/dev/null || true)" == PONG ]]; then return; fi
    sleep 0.05
  done
  cat "$tmp/redis.log" >&2
  return 1
}

redis-server --version
for mode in rdb aof; do
  mkdir "$tmp/$mode"
  aof=no
  if [[ "$mode" == aof ]]; then aof=yes; fi
  start
  printf '\n[%s]\n' "$mode"
  for id in 01 02 03; do
    printf 'SET exhibit:vote:%s -> ' "$id"
    [[ "$(r SET "exhibit:vote:$id" yes)" == OK ]]
    printf 'OK\n'
    if [[ "$mode" == rdb && "$id" == 02 ]]; then
      [[ "$(r SAVE)" == OK ]]
      printf 'SAVE -> OK\n'
    fi
  done
  printf '崩溃前键数：'
  r DBSIZE
  kill -KILL "$pid"
  wait "$pid" 2>/dev/null || true
  pid=""
  rm -f "$tmp/redis.sock"
  start
  printf '恢复后的键：\n'
  r KEYS 'exhibit:vote:*' | sort
  expected=$'exhibit:vote:01\nexhibit:vote:02'
  if [[ "$mode" == aof ]]; then expected="$expected"$'\nexhibit:vote:03'; fi
  [[ "$(r KEYS 'exhibit:vote:*' | sort)" == "$expected" ]]
  r SHUTDOWN NOSAVE >/dev/null
  wait "$pid"
  pid=""
done
