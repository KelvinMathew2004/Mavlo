"""Loopback HTTP fixture for the offline download regression checks."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Lock
import sys
import time
from urllib.parse import parse_qs, urlsplit

PAYLOAD = b"mavlo-fixture-media" * 560_000
REPLACEMENT = b"new-fixture-content" * 560_000
lock = Lock()


class Handler(BaseHTTPRequestHandler):
    emby_attempts = 0

    def do_GET(self):
        parts = urlsplit(self.path)
        token = parse_qs(parts.query).get("token")
        if token not in (["test-token-not-for-storage"], ["rotated-token-not-for-storage"]):
            self.send_error(401)
            return
        if token == ["rotated-token-not-for-storage"] and parts.path == "/jellyfin":
            if not self.headers.get("Range", "").startswith("bytes=") or self.headers.get("If-Range") != '"mavlo-offline-fixture"':
                self.send_error(400)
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
        changed = parts.path == "/changed" and token == ["rotated-token-not-for-storage"]
        payload = REPLACEMENT if changed else PAYLOAD
        if changed:
            # A changed entity must be sent as a fresh 200 response to an old If-Range.
            offset = 0
        if offset >= len(payload):
            self.send_error(416)
            return
        self.send_response(206 if offset else 200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(payload) - offset))
        self.send_header("ETag", '"changed-fixture"' if changed else '"mavlo-offline-fixture"')
        self.send_header("Accept-Ranges", "bytes")
        if offset:
            self.send_header("Content-Range", f"bytes {offset}-{len(payload) - 1}/{len(payload)}")
        self.end_headers()
        try:
            for position in range(offset, len(payload), 128 * 1024):
                self.wfile.write(payload[position:position + 128 * 1024])
                if parts.path in ("/jellyfin", "/changed"):
                    time.sleep(0.025)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, *_):
        pass


with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    Path(sys.argv[1]).write_text(f"http://127.0.0.1:{server.server_port}")
    server.serve_forever()
