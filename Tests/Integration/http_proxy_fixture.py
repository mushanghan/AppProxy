#!/usr/bin/env python3
"""Loopback-only CONNECT proxy + destination. Never changes system preferences."""
import contextlib
import http.server
import json
import pathlib
import select
import socket
import sys
import threading
import time

file = pathlib.Path(sys.argv[1])
counter_lock = threading.Lock()
connects = 0
def snapshot():
    temporary = file.with_suffix(".tmp")
    temporary.write_text(json.dumps({"proxy": proxy.server_port, "destination": destination.server_port, "connects": connects}))
    temporary.chmod(0o600)
    temporary.replace(file)

class Destination(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        time.sleep(0.4)
        self.send_response(200)
        self.end_headers()
        with contextlib.suppress(BrokenPipeError):
            self.wfile.write(b"local-proxy-fixture")
    def log_message(self, *_): pass

destination = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Destination)

class Proxy(http.server.BaseHTTPRequestHandler):
    def do_CONNECT(self):
        global connects
        if self.path != f"127.0.0.1:{destination.server_port}":
            self.send_error(403)
            return
        with counter_lock:
            connects += 1
            snapshot()
        with socket.create_connection(("127.0.0.1", destination.server_port), timeout=3) as upstream:
            self.send_response(200, "Connection established")
            self.end_headers()
            sockets = [self.connection, upstream]
            while True:
                readable, _, _ = select.select(sockets, [], [], 5)
                if not readable: return
                for source in readable:
                    data = source.recv(65536)
                    if not data: return
                    other = upstream if source is self.connection else self.connection
                    other.sendall(data)
    def log_message(self, *_): pass

proxy = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Proxy)
for server in (destination, proxy):
    threading.Thread(target=server.serve_forever, daemon=True).start()
snapshot()
threading.Event().wait()
