#!/usr/bin/env python3
"""Two local HTTP servers for RedirectTests. Port A redirects, both echo request headers as JSON.

The client is pointed at http://127.0.0.1:A/<case>, so a call like systemStats() requests
/<case>/system_stats. /cross goes to port B, /cross-host to localhost on port B, /same stays on A. /sub/.../<name>
answers with the relative Location "<name>2", which stays under /sub (a server behind a path prefix).
"""
import json
import socket
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT_A = int(sys.argv[1]) if len(sys.argv) > 1 else 8091
PORT_B = int(sys.argv[2]) if len(sys.argv) > 2 else 8092


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/cross/"):
            return self.redirect(f"http://127.0.0.1:{PORT_B}/echo")
        if self.path.startswith("/cross-host/"):
            return self.redirect(f"http://localhost:{PORT_B}/echo")
        if self.path.startswith("/same/"):
            return self.redirect("/echo")
        path = self.path.split("?")[0]
        if path.startswith("/sub/") and not path.endswith("2"):
            return self.redirect(path.rsplit("/", 1)[1] + "2")
        echoed = {k.lower(): v for k, v in self.headers.items()}
        echoed["x-path"] = path
        echoed["x-served-by"] = "a" if self.server.server_address[1] == PORT_A else "b"
        body = json.dumps(echoed).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def redirect(self, location):
        self.send_response(302)
        self.send_header("Location", location)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args):
        pass


class Server(ThreadingHTTPServer):
    allow_reuse_address = True


class V6Server(Server):
    address_family = socket.AF_INET6


servers = [Server(("127.0.0.1", PORT_A), Handler), Server(("127.0.0.1", PORT_B), Handler)]
try:
    # localhost may resolve to ::1.
    servers.append(V6Server(("::1", PORT_B), Handler))
except OSError:
    pass
for s in servers[1:]:
    threading.Thread(target=s.serve_forever, daemon=True).start()
servers[0].serve_forever()
