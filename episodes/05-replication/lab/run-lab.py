#!/usr/bin/env python3
"""Redis 第 05 集实验：一主一副本 + 三个 Sentinel（quorum 2），本机独立端口。

拓扑：
  客户端 ──直连──> 主节点 M
  副本 R ──复制──> TCP 代理 PX ──> 主节点 M      （只有复制连接经过代理）
  Sentinel S1/S2/S3 ──直连──> M 和 R             （探测链路全程不经过代理）

步骤（同一条客户端连接）：SET 蓝线 → WAIT 1 1000；SIGKILL 代理切断复制；SET 红线 → WAIT 1 500；
确认 Sentinel 仍能探测两端；SIGKILL 旧主；等 Sentinel 自动切换；在新主上读两条线并写第三条线。
结果写入 lab/results/results.txt，节点与 Sentinel 日志复制到 lab/results/logs/。
只启动、只清理本脚本自己的进程和临时目录。
"""
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "results")
T0 = time.monotonic()
lines = []
checks = []


def log(msg=""):
    s = f"[{time.monotonic() - T0:7.3f}s] {msg}" if msg else ""
    print(s, flush=True)
    lines.append(s)


def check(name, ok):
    checks.append((name, bool(ok)))
    log(f"  检查 {'通过' if ok else '失败'}：{name}")
    if not ok:
        raise SystemExit(f"检查失败：{name}")


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


class Err(str):
    pass


class R:
    """最小 RESP2 客户端：一个对象 = 一条 TCP 连接。"""

    def __init__(self, port, timeout=5):
        self.port = port
        self.s = socket.create_connection(("127.0.0.1", port), timeout=timeout)
        self.f = self.s.makefile("rb")

    def cmd(self, *a):
        out = b"*%d\r\n" % len(a)
        for x in a:
            x = str(x).encode()
            out += b"$%d\r\n%s\r\n" % (len(x), x)
        self.s.sendall(out)
        return self._read()

    def _read(self):
        line = self.f.readline()
        if not line:
            raise ConnectionError("closed")
        t, rest = line[:1], line[1:-2]
        if t == b"+":
            return rest.decode()
        if t == b"-":
            return Err(rest.decode())
        if t == b":":
            return int(rest)
        if t == b"$":
            n = int(rest)
            if n < 0:
                return None
            return self.f.read(n + 2)[:-2].decode()
        if t == b"*":
            n = int(rest)
            if n < 0:
                return None
            return [self._read() for _ in range(n)]
        raise ValueError(line)

    def close(self):
        self.s.close()


def once(port, *a):
    c = R(port, timeout=2)
    try:
        return c.cmd(*a)
    finally:
        c.close()


def info(port, section="replication"):
    d = {}
    for ln in once(port, "INFO", section).splitlines():
        if ":" in ln:
            k, v = ln.split(":", 1)
            d[k] = v
    return d


def kv(arr):
    return dict(zip(arr[0::2], arr[1::2]))


def wait_for(fn, timeout, step=0.05):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        try:
            v = fn()
            if v:
                return v
        except (OSError, ConnectionError):
            pass
        time.sleep(step)
    return None


def main():
    ver = subprocess.run(["redis-server", "--version"], capture_output=True, text=True).stdout.strip()
    tmp = tempfile.mkdtemp(prefix="redis05-kiro.")
    procs = {}
    M, RP, PX = free_port(), free_port(), free_port()
    SP = [free_port() for _ in range(3)]
    try:
        log(ver)
        log(f"临时目录 {tmp}")
        log(f"端口：主 M={M}，副本 R={RP}，复制代理 PX={PX}，Sentinel={SP}（quorum 2）")

        def start(name, args):
            d = os.path.join(tmp, name)
            os.makedirs(d, exist_ok=True)
            procs[name] = subprocess.Popen(args, cwd=d, stdout=open(os.path.join(d, "stdout.log"), "w"), stderr=subprocess.STDOUT)

        common = ["--bind", "127.0.0.1", "--protected-mode", "no", "--save", "", "--appendonly", "no"]
        start("master", ["redis-server", "--port", str(M), *common, "--dir", os.path.join(tmp, "master"), "--logfile", os.path.join(tmp, "master/redis.log")])
        check("主节点 PING", wait_for(lambda: once(M, "PING") == "PONG", 5))
        start("proxy", [sys.executable, os.path.join(HERE, "tcp-proxy.py"), str(PX), str(M)])
        wait_for(lambda: socket.create_connection(("127.0.0.1", PX), timeout=0.5).close() or True, 5)
        start("replica", ["redis-server", "--port", str(RP), *common, "--dir", os.path.join(tmp, "replica"), "--logfile", os.path.join(tmp, "replica/redis.log"), "--replicaof", "127.0.0.1", str(PX)])
        check("副本经代理连上主节点（master_link_status:up）", wait_for(lambda: info(RP).get("master_link_status") == "up", 10))
        ri = info(RP)
        log(f"副本 INFO：master_host={ri['master_host']} master_port={ri['master_port']} master_link_status={ri['master_link_status']}")

        for i, p in enumerate(SP, 1):
            d = os.path.join(tmp, f"s{i}")
            os.makedirs(d, exist_ok=True)
            conf = os.path.join(d, "sentinel.conf")
            with open(conf, "w") as f:
                f.write(f"""port {p}
bind 127.0.0.1
protected-mode no
dir {d}
logfile {d}/sentinel.log
sentinel monitor board 127.0.0.1 {M} 2
sentinel down-after-milliseconds board 1500
sentinel failover-timeout board 60000
sentinel parallel-syncs board 1
""")
            start(f"s{i}", ["redis-sentinel", conf])

        def sentinels_ready():
            for p in SP:
                m = kv(once(p, "SENTINEL", "MASTER", "board"))
                if m["num-slaves"] != "1" or m["num-other-sentinels"] != "2":
                    return False
            return True

        check("三个 Sentinel 都发现了 1 个副本和另外 2 个 Sentinel", wait_for(sentinels_ready, 30, 0.2))
        t_discover = time.monotonic()
        for i, p in enumerate(SP, 1):
            rep = kv(once(p, "SENTINEL", "REPLICAS", "board")[0])
            log(f"S{i}：master=127.0.0.1:{M} 副本={rep['ip']}:{rep['port']} flags={rep['flags']} link={rep['master-link-status']}")
        check("Sentinel 看到的副本地址是副本自己的端口", rep["port"] == str(RP))

        # ---- 同一条客户端连接 ----
        cli = R(M)
        cid = cli.cmd("CLIENT", "ID")
        log("")
        log(f"客户端连接主节点 127.0.0.1:{M}，CLIENT ID = {cid}")
        r = cli.cmd("SET", "board:line:01", "blue")
        log(f"SET board:line:01 blue -> {r}")
        check("蓝线 SET 回 OK", r == "OK")
        w = cli.cmd("WAIT", "1", "1000")
        log(f"WAIT 1 1000 -> {w}")
        check("蓝线 WAIT 返回 1（1 个副本已确认）", w == 1)
        gm, gr = once(M, "GET", "board:line:01"), once(RP, "GET", "board:line:01")
        log(f"主节点 GET board:line:01 -> {gm}；副本 GET board:line:01 -> {gr}")
        check("两端都读到蓝线", gm == "blue" and gr == "blue")

        log("")
        log("切断复制路径：SIGKILL 复制代理（Sentinel 与客户端都直连，不经过它）")
        procs["proxy"].send_signal(signal.SIGKILL)
        procs["proxy"].wait()
        t_cut = time.monotonic()
        check("主节点发现副本断开（connected_slaves:0）", wait_for(lambda: info(M).get("connected_slaves") == "0", 10))
        log(f"  断开用时 {time.monotonic() - t_cut:.3f}s；副本 master_link_status={info(RP).get('master_link_status')}")

        r = cli.cmd("SET", "board:line:02", "red")
        log(f"SET board:line:02 red -> {r}（同一连接 CLIENT ID = {cli.cmd('CLIENT', 'ID')}）")
        check("红线 SET 回 OK", r == "OK")
        w = cli.cmd("WAIT", "1", "500")
        log(f"WAIT 1 500 -> {w}")
        check("红线 WAIT 返回 0（没有副本确认）", w == 0)
        gm, gr = once(M, "GET", "board:line:02"), once(RP, "GET", "board:line:02")
        log(f"主节点 GET board:line:02 -> {gm}；副本 GET board:line:02 -> {gr}")
        check("红线只在旧主上", gm == "red" and gr is None)
        mi = info(M)
        log(f"主节点 master_repl_offset={mi['master_repl_offset']}；副本 slave_repl_offset={info(RP)['slave_repl_offset']}")

        log("")
        log("确认探测链路仍然通（每个 Sentinel 直接问两端）")
        for i, p in enumerate(SP, 1):
            m = kv(once(p, "SENTINEL", "MASTER", "board"))
            rep = kv(once(p, "SENTINEL", "REPLICAS", "board")[0])
            log(f"S{i}：主 flags={m['flags']} last-ping-reply={m['last-ok-ping-reply']}ms；副本 flags={rep['flags']} last-ping-reply={rep['last-ok-ping-reply']}ms master-link-status={rep['master-link-status']}")
            check(f"S{i} 认为主节点正常、副本在线", m["flags"] == "master" and rep["flags"] == "slave")
        check("副本仍指向代理端口（Sentinel 没有改写副本配置）", info(RP)["master_port"] == str(PX))
        log(f"  从 Sentinel 发现副本到此刻 {time.monotonic() - t_discover:.1f}s，小于 failover-timeout 60s")

        log("")
        log(f"SIGKILL 旧主（127.0.0.1:{M}），副本和三个 Sentinel 继续运行")
        cli.close()
        procs["master"].send_signal(signal.SIGKILL)
        procs["master"].wait()
        t_kill = time.monotonic()

        def switched():
            addrs = [once(p, "SENTINEL", "GET-MASTER-ADDR-BY-NAME", "board") for p in SP]
            return addrs if all(a and a[1] == str(RP) for a in addrs) else None

        addrs = wait_for(switched, 40, 0.1)
        check("三个 Sentinel 的主地址都换成了原副本", addrs)
        log(f"  旧主停掉后 {time.monotonic() - t_kill:.2f}s，所有 Sentinel 的 GET-MASTER-ADDR-BY-NAME board -> {addrs[0][0]}:{addrs[0][1]}")
        check("新主 ROLE 为 master", wait_for(lambda: once(RP, "ROLE")[0] == "master", 10))

        log("")
        new = R(RP)
        log(f"客户端按 Sentinel 给出的新地址 127.0.0.1:{RP} 重新连接，ROLE -> {new.cmd('ROLE')[0]}")
        b, rd = new.cmd("GET", "board:line:01"), new.cmd("GET", "board:line:02")
        log(f"新主 GET board:line:01 -> {b}")
        log(f"新主 GET board:line:02 -> {rd}")
        check("新主保留蓝线", b == "blue")
        check("新主没有红线", rd is None)
        r = new.cmd("SET", "board:line:03", "green")
        log(f"新主 SET board:line:03 green -> {r}")
        check("新主写入第三条线成功", r == "OK" and new.cmd("GET", "board:line:03") == "green")
        log(f"新主 DBSIZE -> {new.cmd('DBSIZE')}；KEYS board:* -> {sorted(new.cmd('KEYS', 'board:*'))}")
        new.close()

        time.sleep(1.0)  # 让 Sentinel 把 failover-end 写进日志
        log("")
        log("Sentinel 日志中的切换事件：")
        keys = ("+sdown", "+odown", "+try-failover", "+vote-for-leader", "+elected-leader", "+selected-slave", "+promoted-slave", "+failover-end", "+switch-master", "+fix-slave-config", "-failover-abort")
        fix = False
        for i in range(1, 4):
            for ln in open(os.path.join(tmp, f"s{i}/sentinel.log"), errors="replace"):
                if any(k in ln for k in keys):
                    log(f"  S{i} {ln.strip()}")
                    fix = fix or "+fix-slave-config" in ln
        check("没有出现 +fix-slave-config（复制路径全程经代理）", not fix)
    finally:
        for name, p in procs.items():
            if p.poll() is None:
                p.terminate()
                try:
                    p.wait(3)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait()
        logs = os.path.join(OUT, "logs")
        shutil.rmtree(logs, ignore_errors=True)
        os.makedirs(logs, exist_ok=True)
        for name in ("master", "replica", "s1", "s2", "s3"):
            for fn in ("redis.log", "sentinel.log", "sentinel.conf"):
                src = os.path.join(tmp, name, fn)
                if os.path.exists(src):
                    shutil.copy(src, os.path.join(logs, f"{name}-{fn}"))
        shutil.rmtree(tmp, ignore_errors=True)
        ok = bool(checks) and all(c[1] for c in checks)
        lines.append("")
        lines.append(f"结果：{'全部检查通过' if ok else '有检查失败'}（{sum(c[1] for c in checks)}/{len(checks)}）；临时目录与本脚本启动的进程已清理")
        with open(os.path.join(OUT, "results.txt"), "w") as f:
            f.write("\n".join(lines) + "\n")
        with open(os.path.join(OUT, "checks.json"), "w") as f:
            json.dump(checks, f, ensure_ascii=False, indent=1)
        print(lines[-1])


if __name__ == "__main__":
    main()
