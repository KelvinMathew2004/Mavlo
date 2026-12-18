"""Loopback HTTP fixture for the offline download regression checks."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Lock
import sys
import time
from urllib.parse import parse_qs, urlsplit

PAYLOAD = b"mavlo-fixture-media" * 560_000
lock = Lock()


class Handler(BaseHTTPRequestHandler):
    emby_attempts = 0

    def do_GET(self):
        parts = urlsplit(self.path)
        if parse_qs(parts.query).get("token") != ["test-token-not-for-storage"]:
            self.send_error(401)
            return

        if parts.path == "/emby":
            with lock:
                Handler.emby_attempts += 1
                if Handler.emby_attempts == 1:
                    self.send_error(503)
                    return
        if parts.path == "/login":
            data = b"<html>Sign in</html>"
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return

        range_header = self.headers.get("Range", "")
        offset = int(range_header.removeprefix("bytes=").split("-")[0]) if range_header.startswith("bytes=") else 0
        if offset >= len(PAYLOAD):
            self.send_error(416)
            return
        self.send_response(206 if offset else 200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(PAYLOAD) - offset))
        self.send_header("ETag", '"mavlo-offline-fixture"')
        self.send_header("Accept-Ranges", "bytes")
        if offset:
            self.send_header("Content-Range", f"bytes {offset}-{len(PAYLOAD) - 1}/{len(PAYLOAD)}")
        self.end_headers()
        try:
            for position in range(offset, len(PAYLOAD), 128 * 1024):
                self.wfile.write(PAYLOAD[position:position + 128 * 1024])
                if parts.path == "/jellyfin":
                    time.sleep(0.025)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, *_):
        pass


with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    Path(sys.argv[1]).write_text(f"http://127.0.0.1:{server.server_port}")
    server.serve_forever()
