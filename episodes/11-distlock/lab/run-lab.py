#!/usr/bin/env python3
"""第 11 集：租约过期后旧任务仍可写。SQLite 为结果接收端。"""
import sqlite3, subprocess, tempfile, time, uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "lab" / "results.txt"
PORT = 20004
LOCK = "lock:poster:42"
PX = 200  # ms

tmp = Path(tempfile.mkdtemp(prefix="redis11."))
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
db = sqlite3.connect(tmp / "poster.db")
db.execute("CREATE TABLE result (job TEXT PRIMARY KEY, seq INTEGER NOT NULL, body TEXT NOT NULL)")
db.commit()

UNLOCK = """
if redis.call('GET', KEYS[1]) == ARGV[1] then
  return redis.call('DEL', KEYS[1])
else
  return 0
end
"""
ACCEPT = """
-- simulated in sqlite; documented here for the video
"""

token_a = "tok-A-" + uuid.uuid4().hex[:8]
token_b = "tok-B-" + uuid.uuid4().hex[:8]
# 实验控制器发号
seq_a, seq_b = 1, 2

log = []
def rec(s): log.append(s)

# A 获取租约，暂停直到确认过期
r = redis("SET", LOCK, token_a, "NX", "PX", str(PX))
rec(f"A SET {LOCK} {token_a} NX PX {PX} -> {r}")
rec(f"controller issued seq A={seq_a}")
time.sleep(PX / 1000 + 0.05)
exists = redis("EXISTS", LOCK)
ttl = redis("PTTL", LOCK)
rec(f"after wait EXISTS={exists} PTTL={ttl}")

# B 获取新租约并写成品 seq=2
r = redis("SET", LOCK, token_b, "NX", "PX", "2000")
rec(f"B SET {LOCK} {token_b} NX PX 2000 -> {r}")
rec(f"controller issued seq B={seq_b}")
db.execute("INSERT INTO result VALUES ('42', ?, ?)", (seq_b, "poster-B"))
db.commit()
rec("B SQLite INSERT seq=2 body=poster-B -> ok")

# Round 1: 裸 DEL 误删 B 的锁
redis("SET", LOCK, token_b, "NX", "PX", "5000") or redis("SET", LOCK, token_b, "PX", "5000")
# ensure B holds
redis("SET", LOCK, token_b)
naked = redis("DEL", LOCK)
after_naked = redis("GET", LOCK) or "(nil)"
rec(f"[naked DEL] A DEL {LOCK} -> {naked}; GET -> {after_naked}")

# Round 2: 原子比较持有者
redis("SET", LOCK, token_b)
cmp_wrong = redis("EVAL", UNLOCK, "1", LOCK, token_a)
still = redis("GET", LOCK)
cmp_right = redis("EVAL", UNLOCK, "1", LOCK, token_b)
rec(f"[compare DEL] A EVAL token_a -> {cmp_wrong}; GET still {still}")
rec(f"[compare DEL] B-owner EVAL token_b -> {cmp_right}")

# Round 3: 结果接收。B 已写入 seq=2。A 用 seq=1 覆盖。
# 无条件写
db.execute("DELETE FROM result")
db.execute("INSERT INTO result VALUES ('42', 2, 'poster-B')")
db.commit()
db.execute("INSERT OR REPLACE INTO result VALUES ('42', 1, 'poster-A')")
db.commit()
uncond = db.execute("SELECT seq, body FROM result WHERE job='42'").fetchone()
rec(f"[unconditional] after A seq=1 replace -> seq={uncond[0]} body={uncond[1]}")

# 单调序号原子拒绝
db.execute("DELETE FROM result")
db.execute("INSERT INTO result VALUES ('42', 2, 'poster-B')")
db.commit()
cur = db.execute("SELECT seq FROM result WHERE job='42'").fetchone()[0]
if seq_a <= cur:
    rec(f"[monotonic] A seq={seq_a} <= current {cur} -> rejected")
    mono = db.execute("SELECT seq, body FROM result WHERE job='42'").fetchone()
else:
    db.execute("UPDATE result SET seq=?, body=? WHERE job='42'", (seq_a, "poster-A"))
    db.commit()
    rec("unexpected accept")
    mono = db.execute("SELECT seq, body FROM result WHERE job='42'").fetchone()
rec(f"[monotonic] remains seq={mono[0]} body={mono[1]}")

lines = [
    f"Redis {ver}",
    f"port {PORT}",
    f"key {LOCK}  # 海报 42 的租约",
    f"tokens A={token_a} B={token_b}",
    f"seqs issued by controller A={seq_a} B={seq_b}",
    f"PX {PX} ms",
    "",
    *log,
]
OUT.write_text("\n".join(lines) + "\n")
print(OUT.read_text())
redis("SHUTDOWN", "NOSAVE")
print("OK", OUT)
