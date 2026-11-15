#!/usr/bin/env bash
# 第 7 集：延迟排查 · 有界 Lua 占用命令执行，拖慢另一客户端 GET
# 隔离：临时目录、独立端口 19001。计时用长连接，不含 redis-cli 进程开销。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/lab/results.txt"
TMP="$(mktemp -d /tmp/redis07.XXXXXX)"
PORT=19001
KEY='room:7:status'
TARGET_MS=180
BUSY_LIMIT_MS=5000

cleanup() {
  redis-cli -p "$PORT" SHUTDOWN NOSAVE >/dev/null 2>&1 || true
  wait 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$TMP/data"
cat >"$TMP/redis.conf" <<EOF
port $PORT
bind 127.0.0.1
protected-mode no
dir $TMP/data
daemonize yes
pidfile $TMP/redis.pid
save ""
appendonly no
slowlog-log-slower-than 1000
slowlog-max-len 32
lua-time-limit $BUSY_LIMIT_MS
io-threads 4
io-threads-do-reads yes
EOF

redis-server "$TMP/redis.conf"
for _ in $(seq 1 80); do
  redis-cli -p "$PORT" PING 2>/dev/null | grep -q PONG && break
  sleep 0.05
done

python3 - "$PORT" "$KEY" "$TARGET_MS" "$OUT" <<'PY'
import socket, statistics, subprocess, sys, time

port, key, target_ms, out_path = int(sys.argv[1]), sys.argv[2], int(sys.argv[3]), sys.argv[4]
cli = ["redis-cli", "-p", str(port)]

def cli_run(*args, timeout=10):
    r = subprocess.run(cli + list(args), capture_output=True, text=True, timeout=timeout)
    return (r.stdout + r.stderr).strip()

class Redis:
    def __init__(self, port):
        self.s = socket.create_connection(("127.0.0.1", port), 2)
        self.s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.f = self.s.makefile("rwb", buffering=0)
    def cmd(self, *parts):
        buf = f"*{len(parts)}\r\n".encode()
        for p in parts:
            b = str(p).encode()
            buf += f"${len(b)}\r\n".encode() + b + b"\r\n"
        self.f.write(buf)
        return self._read()
    def _read(self):
        line = self.f.readline()
        if not line:
            raise RuntimeError("eof")
        t, rest = line[:1], line[1:].rstrip(b"\r\n")
        if t == b"+":
            return rest.decode()
        if t == b"-":
            return "ERR " + rest.decode()
        if t == b":":
            return int(rest)
        if t == b"$":
            n = int(rest)
            if n < 0:
                return None
            data = self.f.read(n)
            self.f.read(2)
            return data.decode()
        if t == b"*":
            n = int(rest)
            return [self._read() for _ in range(n)]
        raise RuntimeError(line)
    def close(self):
        self.s.close()

ver_line = next(ln for ln in cli_run("INFO", "server").splitlines() if ln.startswith("redis_version:"))
cli_run("CONFIG", "SET", "slowlog-log-slower-than", "1000")
cli_run("SLOWLOG", "RESET")
a = Redis(port)
a.cmd("SET", key, "ready")
lua = "local n=0; for i=1,tonumber(ARGV[1]) do n=n+i%7 end; return n"

def eval_ms(n):
    t0 = time.perf_counter()
    a.cmd("EVAL", lua, "0", str(n))
    return (time.perf_counter() - t0) * 1000

n = 2_000_000
last = 0
for _ in range(14):
    last = eval_ms(n)
    if abs(last - target_ms) < 30:
        break
    n = max(80_000, int(n * (target_ms / max(last, 1))))

def timed_get(c):
    t0 = time.perf_counter()
    v = c.cmd("GET", key)
    return (time.perf_counter() - t0) * 1000, v

b = Redis(port)
base = [timed_get(b)[0] for _ in range(40)]
base.sort()

# 工作区间：A 执行有界 Lua，B 在另一条连接上连续 GET
busy = []
t0 = time.perf_counter()
# 先发 EVAL（不读完），再让 B 连发 GET
eval_sock = Redis(port)
payload = f"*4\r\n$4\r\nEVAL\r\n${len(lua)}\r\n{lua}\r\n$1\r\n0\r\n${len(str(n))}\r\n{n}\r\n".encode()
eval_sock.f.write(payload)
# 给命令进入执行队列一点时间
time.sleep(0.01)
while True:
    ms, val = timed_get(b)
    busy.append(ms)
    # EVAL 一结束，后续 GET 会回到基线量级
    if ms < max(8.0, statistics.median(base) * 4) and len(busy) > 2:
        break
    if time.perf_counter() - t0 > 4:
        break
eval_reply = eval_sock._read()
eval_ms_run = (time.perf_counter() - t0) * 1000
busy.sort()

slog = cli_run("SLOWLOG", "GET", "6")
cfg_io = cli_run("CONFIG", "GET", "io-threads").replace("\n", " ")
cfg_lua = cli_run("CONFIG", "GET", "lua-time-limit").replace("\n", " ")
cfg_slow = cli_run("CONFIG", "GET", "slowlog-log-slower-than").replace("\n", " ")
info_clients = cli_run("INFO", "clients")
connected = next((ln for ln in info_clients.splitlines() if ln.startswith("connected_clients:")), "")

def pct(xs, p):
    if not xs:
        return 0.0
    k = min(len(xs) - 1, max(0, int(round((p / 100.0) * (len(xs) - 1)))))
    return xs[k]

# 拆开：排队等待的 GET vs EVAL 结束后的 GET
queued = [x for x in busy if x >= 20]
fast = [x for x in busy if x < 20]

lines = [
    f"Redis {ver_line}",
    f"port {port}",
    f"key {key}=ready  # 练习房间 7 的状态：可用",
    "",
    "[config]",
    cfg_io,
    cfg_lua,
    cfg_slow,
    "io-threads-do-reads yes",
    connected,
    "",
    "[workload]",
    f"EVAL loop n={n}  calibrated_ms={last:.1f}  overlapped_client_span_ms={eval_ms_run:.1f}",
    f"lua-time-limit 5000 ms; this EVAL stays below the busy-script kill threshold",
    f"EVAL return {eval_reply}",
    "",
    "[baseline B GET, A idle, persistent connection]",
    f"samples {len(base)}  min_ms={base[0]:.3f}  p50_ms={pct(base,50):.3f}  p95_ms={pct(base,95):.3f}  max_ms={base[-1]:.3f}",
    "",
    "[B GET during A EVAL]",
    f"samples {len(busy)}  queued(>=20ms) {len(queued)}  after_eval(<20ms) {len(fast)}",
    f"all min_ms={busy[0]:.3f}  p50_ms={pct(busy,50):.3f}  max_ms={busy[-1]:.3f}",
]
if queued:
    q = sorted(queued)
    lines.append(f"queued min_ms={q[0]:.3f}  p50_ms={pct(q,50):.3f}  max_ms={q[-1]:.3f}")
if fast:
    f = sorted(fast)
    lines.append(f"after_eval min_ms={f[0]:.3f}  p50_ms={pct(f,50):.3f}  max_ms={f[-1]:.3f}")
lines += ["", "[SLOWLOG GET 6]", slog, "", "[note]",
          "SLOWLOG duration is command execution time inside Redis, in microseconds.",
          "B GET client wait includes queueing behind EVAL; GET itself is not the slow command.",
          "io-threads=4 is enabled: network I/O can use extra threads; this EVAL/GET still run on the command thread."]
text = "\n".join(lines) + "\n"
open(out_path, "w").write(text)
print(text)
a.close(); b.close(); eval_sock.close()
if not queued:
    sys.exit("FAIL: no queued GET samples")
if pct(base, 50) > 5:
    sys.exit("FAIL: baseline GET too slow for a persistent connection")
PY

echo "OK results -> $OUT"
