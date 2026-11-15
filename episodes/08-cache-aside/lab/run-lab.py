#!/usr/bin/env python3
"""第 8 集：旁路缓存竞态。SQLite 为预约库，Redis 为缓存。屏障稳定交错。"""
import json, os, sqlite3, subprocess, tempfile, threading, time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "lab" / "results.txt"
PORT = 20001
KEY = "room:7:booking"
VER_KEY = "room:7:booking:ver"
TTL = 30

tmp = Path(tempfile.mkdtemp(prefix="redis08."))
db_path = tmp / "booking.db"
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

conn = sqlite3.connect(db_path, check_same_thread=False)
conn.execute("CREATE TABLE booking (room TEXT PRIMARY KEY, status TEXT NOT NULL, ver INTEGER NOT NULL)")
conn.execute("INSERT INTO booking VALUES ('7','free',1)")
conn.commit()

def db_get():
    row = conn.execute("SELECT status, ver FROM booking WHERE room='7'").fetchone()
    return row[0], row[1]

def db_set(status):
    conn.execute("UPDATE booking SET status=?, ver=ver+1 WHERE room='7'", (status,))
    conn.commit()
    return db_get()

got_free = threading.Event()
writer_done = threading.Event()
log = []
lock = threading.Lock()
def rec(msg):
    with lock:
        log.append(msg)

# 读：缓存未命中 → 读库 free → 暂停 → 回填
def reader_stale():
    miss = redis("GET", KEY)
    rec(f"R GET {KEY} -> {miss or '(nil)'}")
    status, ver_at_read = db_get()
    rec(f"R SQLite SELECT -> status={status} ver={ver_at_read}")
    got_free.set()
    writer_done.wait(5)
    setr = redis("SET", KEY, status)
    rec(f"R SET {KEY} {status} -> {setr}")

# 写：提交 booked，删缓存
def writer():
    got_free.wait(5)
    st, ver2 = db_set("booked")
    rec(f"W SQLite UPDATE booked -> status={st} ver={ver2}")
    d = redis("DEL", KEY)
    rec(f"W DEL {KEY} -> {d}")
    writer_done.set()

t1 = threading.Thread(target=reader_stale)
t2 = threading.Thread(target=writer)
t1.start(); t2.start(); t1.join(); t2.join()

db_after, ver_after = db_get()
cache_after = redis("GET", KEY) or "(nil)"
rec(f"AFTER db={db_after} ver={ver_after} cache={cache_after}")

# 第二轮：版本水位拦住旧回填
redis("FLUSHDB")
conn.execute("UPDATE booking SET status='free', ver=1 WHERE room='7'")
conn.commit()
got_free.clear(); writer_done.clear()
versioned_log = []

LUA = """
local cur = tonumber(redis.call('GET', KEYS[2]) or '0')
local incoming = tonumber(ARGV[2])
if incoming > cur then
  redis.call('SET', KEYS[1], ARGV[1])
  redis.call('SET', KEYS[2], incoming)
  return 'accepted'
end
return 'rejected'
"""

def reader_versioned():
    miss = redis("GET", KEY)
    versioned_log.append(f"R2 GET {KEY} -> {miss or '(nil)'}")
    status, ver_at_read = db_get()
    versioned_log.append(f"R2 SQLite SELECT -> status={status} ver={ver_at_read}")
    got_free.set()
    writer_done.wait(5)
    out = redis("EVAL", LUA, "2", KEY, VER_KEY, status, str(ver_at_read))
    versioned_log.append(f"R2 EVAL fill status={status} ver={ver_at_read} -> {out}")

def writer2():
    got_free.wait(5)
    st, ver2 = db_set("booked")
    versioned_log.append(f"W2 SQLite UPDATE booked -> status={st} ver={ver2}")
    redis("SET", VER_KEY, str(ver2))
    d = redis("DEL", KEY)
    fill = redis("SET", KEY, st)
    versioned_log.append(f"W2 DEL {KEY} -> {d}; SET {VER_KEY} {ver2}; SET {KEY} {st} -> {fill}")
    writer_done.set()

t1 = threading.Thread(target=reader_versioned)
t2 = threading.Thread(target=writer2)
t1.start(); t2.start(); t1.join(); t2.join()
db2, ver2 = db_get()
cache2 = redis("GET", KEY) or "(nil)"
ver_cache = redis("GET", VER_KEY) or "(nil)"
versioned_log.append(f"AFTER2 db={db2} ver={ver2} cache={cache2} ver_key={ver_cache}")

ttl_note = f"TTL example CONFIG: SET {KEY} EX {TTL} would expire stale fill in {TTL}s"

lines = [
    f"Redis {ver}",
    f"port {PORT}",
    f"key {KEY}  # 排练室 7 的预约：free=空闲 booked=已预约",
    f"sqlite {db_path.name}",
    "",
    "[stale fill]",
    *log,
    "",
    "[versioned fill]",
    *versioned_log,
    "",
    f"[ttl] {ttl_note}",
]
OUT.write_text("\n".join(lines) + "\n")
print(OUT.read_text())
redis("SHUTDOWN", "NOSAVE")
# keep sqlite copy
(ROOT / "lab" / "results.txt")
print("OK", OUT)
