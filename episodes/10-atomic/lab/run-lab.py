#!/usr/bin/env python3
"""第 10 集：丢失更新 vs DECR vs WATCH 重试 vs Lua 有余位才扣减。"""
import subprocess, tempfile, threading, time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "lab" / "results.txt"
PORT = 20003
KEY = "talk:18:seats"

tmp = Path(tempfile.mkdtemp(prefix="redis10."))
conf = tmp / "redis.conf"
conf.write_text(f"""
port {PORT}
bind 127.0.0.1
protected-mode no
dir {tmp}
daemonize yes
pidfile {tmp}/redis.pid
save ""
appendonly no
""")
subprocess.check_call(["redis-server", str(conf)])
for _ in range(80):
    r = subprocess.run(["redis-cli", "-p", str(PORT), "PING"], capture_output=True, text=True)
    if "PONG" in r.stdout:
        break
    time.sleep(0.05)

def redis(*args):
    r = subprocess.run(["redis-cli", "-p", str(PORT), *map(str, args)], capture_output=True, text=True)
    return (r.stdout + r.stderr).strip()

ver = next(ln for ln in redis("INFO", "server").splitlines() if ln.startswith("redis_version:"))

# --- lost update ---
redis("SET", KEY, "2")
seen = {}
barrier = threading.Barrier(2)
out_lock = threading.Lock()
lost_log = []

def lost(name):
    barrier.wait()
    v = redis("GET", KEY)
    with out_lock:
        lost_log.append(f"{name} GET -> {v}")
        seen[name] = v
    barrier.wait()
    r = redis("SET", KEY, "1")
    with out_lock:
        lost_log.append(f"{name} SET 1 -> {r}")

t1 = threading.Thread(target=lost, args=("A",))
t2 = threading.Thread(target=lost, args=("B",))
t1.start(); t2.start(); t1.join(); t2.join()
lost_final = redis("GET", KEY)
lost_log.append(f"final GET -> {lost_final}")

# --- DECR twice ---
redis("SET", KEY, "2")
d1 = redis("DECR", KEY)
d2 = redis("DECR", KEY)
decr_final = redis("GET", KEY)

# --- WATCH: A first EXEC, B conflict then retry ---
redis("SET", KEY, "2")
watch_log = []

# Use redis-cli persistent-ish via subprocess with a small protocol helper
import socket

class R:
    def __init__(self):
        self.s = socket.create_connection(("127.0.0.1", PORT), 2)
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
            data = self.f.read(n); self.f.read(2)
            return data.decode()
        if t == b"*":
            n = int(rest)
            if n < 0:
                return None
            return [self._read() for _ in range(n)]
        raise RuntimeError(line)

a, b = R(), R()
ready = threading.Barrier(2)
a_execed = threading.Event()

def watch_a():
    watch_log.append(f"A WATCH -> {a.cmd('WATCH', KEY)}")
    ready.wait()
    va = a.cmd("GET", KEY)
    watch_log.append(f"A GET after WATCH -> {va}")
    ready.wait()
    watch_log.append(f"A MULTI -> {a.cmd('MULTI')}")
    watch_log.append(f"A SET queued -> {a.cmd('SET', KEY, '1')}")
    ex = a.cmd("EXEC")
    watch_log.append(f"A EXEC -> {ex}")
    a_execed.set()

def watch_b():
    watch_log.append(f"B WATCH -> {b.cmd('WATCH', KEY)}")
    ready.wait()
    vb = b.cmd("GET", KEY)
    watch_log.append(f"B GET after WATCH -> {vb}")
    ready.wait()
    a_execed.wait(5)
    watch_log.append(f"B MULTI -> {b.cmd('MULTI')}")
    watch_log.append(f"B SET queued -> {b.cmd('SET', KEY, '1')}")
    ex = b.cmd("EXEC")
    watch_log.append(f"B EXEC -> {ex!r}")
    # retry
    watch_log.append(f"B WATCH retry -> {b.cmd('WATCH', KEY)}")
    v2 = b.cmd("GET", KEY)
    watch_log.append(f"B GET retry -> {v2}")
    watch_log.append(f"B MULTI retry -> {b.cmd('MULTI')}")
    nxt = str(int(v2) - 1)
    watch_log.append(f"B SET queued retry {nxt} -> {b.cmd('SET', KEY, nxt)}")
    ex2 = b.cmd("EXEC")
    watch_log.append(f"B EXEC retry -> {ex2}")

ta = threading.Thread(target=watch_a)
tb = threading.Thread(target=watch_b)
ta.start(); tb.start(); ta.join(); tb.join()
watch_final = redis("GET", KEY)

# --- Lua remaining-only ---
LUA = """
local n = tonumber(redis.call('GET', KEYS[1]) or '0')
if n <= 0 then return {0, 'full'} end
n = redis.call('DECR', KEYS[1])
return {n, 'ok'}
"""
redis("SET", KEY, "2")
lua1 = redis("EVAL", LUA, "1", KEY)
lua2 = redis("EVAL", LUA, "1", KEY)
lua3 = redis("EVAL", LUA, "1", KEY)
lua_final = redis("GET", KEY)

lines = [
    f"Redis {ver}",
    f"port {PORT}",
    f"key {KEY}=2  # 展馆小讲堂 18 号，剩余名额",
    "",
    "[lost update GET then SET]",
    *lost_log,
    "",
    "[DECR twice]",
    f"DECR -> {d1}",
    f"DECR -> {d2}",
    f"final GET -> {decr_final}",
    "",
    "[WATCH MULTI EXEC]",
    *watch_log,
    f"final GET -> {watch_final}",
    "",
    "[Lua remaining-only]",
    f"EVAL1 -> {lua1.replace(chr(10),' ')}",
    f"EVAL2 -> {lua2.replace(chr(10),' ')}",
    f"EVAL3 extra -> {lua3.replace(chr(10),' ')}",
    f"final GET -> {lua_final}",
]
OUT.write_text("\n".join(lines) + "\n")
print(OUT.read_text())
assert lost_final == "1"
assert decr_final == "0"
assert watch_final == "0"
assert lua_final == "0"
assert "full" in lua3
redis("SHUTDOWN", "NOSAVE")
print("OK", OUT)
