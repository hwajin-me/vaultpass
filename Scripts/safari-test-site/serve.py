"""Serves the Safari extension test pages over HTTPS on localhost:8443 (Simulator journeys).
Run: python3 -I serve.py CERT KEY  (Scripts/safari-sim-test.sh makes both, outside the repo)."""
import http.server, os, ssl, sys

context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2]))
os.chdir(os.path.dirname(os.path.abspath(__file__)))


class Server(http.server.ThreadingHTTPServer):
    # Each connection is wrapped on its own thread: a slow TLS handshake does not stall the others.
    def get_request(self):
        sock, address = self.socket.accept()
        return context.wrap_socket(sock, server_side=True, do_handshake_on_connect=False), address


Server(('127.0.0.1', 8443), http.server.SimpleHTTPRequestHandler).serve_forever()
