#!/usr/bin/env python3
"""第 9 集：热点击穿。热点键到期后，对比各自回源 vs 进程内按键合并。"""
import json, os, subprocess, tempfile, threading, time
from pathlib import Path
from concurrent.futures import ThreadPoolExecutor, as_completed

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "lab" / "results.txt"
PORT = 20002
KEY = "station:7:departures"
N = 8
DB_DELAY_MS = 80
PAYLOAD = "7:18,7:32,7:55"

tmp = Path(tempfile.mkdtemp(prefix="redis09."))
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
db_hits = {"n": 0}
db_lock = threading.Lock()

def db_load():
    with db_lock:
        db_hits["n"] += 1
        n = db_hits["n"]
    time.sleep(DB_DELAY_MS / 1000)
    return PAYLOAD, n

def round_each(n_readers):
    redis("SET", KEY, PAYLOAD, "EX", "1")
    time.sleep(1.15)
    assert redis("GET", KEY) in ("", "(nil)") or redis("EXISTS", KEY) == "0"
    barrier = threading.Barrier(n_readers)
    results = [None] * n_readers
    db_hits["n"] = 0

    def worker(i):
        barrier.wait()
        v = redis("GET", KEY)
        if not v or v == "(nil)":
            payload, _ = db_load()
            redis("SET", KEY, payload, "EX", "30")
            results[i] = payload
        else:
            results[i] = v

    ts = [threading.Thread(target=worker, args=(i,)) for i in range(n_readers)]
    for t in ts: t.start()
    for t in ts: t.join()
    return list(results), db_hits["n"]

def round_singleflight(n_readers):
    redis("DEL", KEY)
    barrier = threading.Barrier(n_readers)
    results = [None] * n_readers
    db_hits["n"] = 0
    flight = {"ev": None, "val": None}
    flight_lock = threading.Lock()

    def worker(i):
        barrier.wait()
        v = redis("GET", KEY)
        if v and v != "(nil)":
            results[i] = v
            return
        leader = False
        with flight_lock:
            if flight["ev"] is None:
                flight["ev"] = threading.Event()
                leader = True
            ev = flight["ev"]
        if leader:
            payload, _ = db_load()
            redis("SET", KEY, payload, "EX", "30")
            flight["val"] = payload
            ev.set()
            results[i] = payload
        else:
            ev.wait(5)
            results[i] = flight["val"]

    ts = [threading.Thread(target=worker, args=(i,)) for i in range(n_readers)]
    for t in ts: t.start()
    for t in ts: t.join()
    return list(results), db_hits["n"]

# 确保键先存在再过期
redis("SET", KEY, PAYLOAD, "EX", "1")
ttl1 = redis("TTL", KEY)
time.sleep(1.2)
exists_after = redis("EXISTS", KEY)
r1, hits1 = round_each(N)
# 清掉上一轮写回，再跑合并（同一批请求、同一延迟）
r2, hits2 = round_singleflight(N)

lines = [
    f"Redis {ver}",
    f"port {PORT}",
    f"key {KEY}={PAYLOAD}  # 7 号站未来几班车",
    f"readers {N}  db_delay_ms {DB_DELAY_MS}",
    "",
    "[expire]",
    f"SET {KEY} EX 1, TTL={ttl1}",
    f"after sleep EXISTS -> {exists_after}",
    "",
    "[round1 each miss loads]",
    f"results {r1}",
    f"unique {set(r1)}",
    f"db_hits {hits1}",
    "",
    "[round2 in-process merge]",
    f"results {r2}",
    f"unique {set(r2)}",
    f"db_hits {hits2}",
    "",
    "[note] merge is in-process only; other app instances may still each load once.",
]
OUT.write_text("\n".join(lines) + "\n")
print(OUT.read_text())
assert hits1 == N, hits1
assert hits2 == 1, hits2
assert set(r1) == {PAYLOAD} and set(r2) == {PAYLOAD}
redis("SHUTDOWN", "NOSAVE")
print("OK", OUT)
