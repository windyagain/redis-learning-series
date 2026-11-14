#!/usr/bin/env python3
"""复制路径代理：只转发副本 -> 主节点的复制连接。被 SIGKILL 时所有转发连接立即断开，端口不再监听。
用法：tcp-proxy.py <监听端口> <主节点端口>"""
import socket
import sys
import threading

lport, tport = int(sys.argv[1]), int(sys.argv[2])
srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", lport))
srv.listen(16)
print(f"proxy 127.0.0.1:{lport} -> 127.0.0.1:{tport}", flush=True)


def pipe(a, b):
    try:
        while True:
            d = a.recv(65536)
            if not d:
                break
            b.sendall(d)
    except OSError:
        pass
    finally:
        for s in (a, b):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


while True:
    c, _ = srv.accept()
    try:
        u = socket.create_connection(("127.0.0.1", tport))
    except OSError:
        c.close()
        continue
    threading.Thread(target=pipe, args=(c, u), daemon=True).start()
    threading.Thread(target=pipe, args=(u, c), daemon=True).start()
