#!/usr/bin/env python3
"""A TCP proxy that slows the server's answers, for scripts/smoke_pg.sh.

Usage: slow_proxy.py LISTEN_PORT TARGET_PORT BYTES_PER_SECOND

Forwards every connection to 127.0.0.1 LISTEN_PORT to 127.0.0.1 TARGET_PORT. What
the client sends goes through at once; what the server answers goes back at
BYTES_PER_SECOND at most, so a large result takes long enough to overlap the
client's other work on the same connection.
"""
import socket
import sys
import threading
import time

listen_port, target_port, rate = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
CHUNK = 16384


def pump(src, dst, limit):
    try:
        while True:
            data = src.recv(CHUNK)
            if not data:
                break
            dst.sendall(data)
            if limit:
                time.sleep(len(data) / limit)
    except OSError:
        pass
    for s in (src, dst):
        try:
            s.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass


def serve(client):
    try:
        server = socket.create_connection(("127.0.0.1", target_port))
    except OSError:
        client.close()
        return
    threading.Thread(target=pump, args=(client, server, 0), daemon=True).start()
    threading.Thread(target=pump, args=(server, client, rate), daemon=True).start()


ls = socket.socket()
ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
ls.bind(("127.0.0.1", listen_port))
ls.listen(16)
while True:
    conn, _ = ls.accept()
    serve(conn)
