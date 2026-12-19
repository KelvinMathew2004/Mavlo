"""Loopback HTTP fixture for the offline download regression checks."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Lock
import json
import sys
import time
from urllib.parse import parse_qs, urlsplit

PAYLOAD = b"mavlo-fixture-media" * 560_000
REPLACEMENT = b"new-fixture-content" * 560_000
lock = Lock()


class Handler(BaseHTTPRequestHandler):
    emby_attempts = 0

    def reply(self, value, status=200):
        payload = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_POST(self):
        parts = urlsplit(self.path)
        if parts.path == "/UserItems/older/UserData" and self.headers.get("X-Emby-Token") == "watch-token":
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            if parse_qs(parts.query).get("userId") == ["fixture-user"] and body.get("PlaybackPositionTicks") == 2400000000 and body.get("Played") is False:
                self.reply({})
                return
        self.reply({}, 400)

    def do_GET(self):
        parts = urlsplit(self.path)
        if parts.path in ("/Users/Me", "/Items/older", "/Items/newer"):
            if self.headers.get("X-Emby-Token") != "watch-token":
                self.reply({}, 401)
                return
            if parts.path == "/Users/Me":
                self.reply({"Id": "fixture-user"})
                return
            if parse_qs(parts.query).get("userId") != ["fixture-user"]:
                self.reply({}, 403)
                return
            self.reply({"RunTimeTicks": 12000000000, "UserData": {
                "PlaybackPositionTicks": 6000000000, "Played": False,
                "LastPlayedDate": "2090-01-01T00:00:00Z" if parts.path.endswith("newer") else "2020-01-01T00:00:00Z"
            }})
            return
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
        if parts.path == "/sidecar":
            data = b"1\n00:00:02,000 --> 00:00:03,000\nFixture subtitle\n"
            self.send_response(200)
            self.send_header("Content-Type", "application/x-subrip")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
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
