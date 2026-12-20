"""Loopback-only Safari QA fixture. Pass a simulator-trusted localhost cert and key.
No user data is submitted: inputs intentionally have no name attributes.
"""
from http.server import BaseHTTPRequestHandler, HTTPServer
from ssl import SSLContext, PROTOCOL_TLS_SERVER
from pathlib import Path
import sys

LOGIN = Path(__file__).with_name("safari-login.html").read_bytes()


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        body = LOGIN if self.path == "/" else b"<title>QA complete</title><h1>QA complete</h1>"
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


if __name__ == "__main__":
    tls = SSLContext(PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(sys.argv[1], sys.argv[2])
    with HTTPServer(("127.0.0.1", 47886), Fixture) as server:
        server.socket = tls.wrap_socket(server.socket, server_side=True)
        server.serve_forever()
