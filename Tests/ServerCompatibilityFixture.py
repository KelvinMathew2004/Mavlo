"""Strict loopback fixtures for the three server protocols.

Each dialect has its own token, account, item, alternate media IDs and write routes.
The fixture rejects the wrong token/header, account, ID, operation or progress units.
"""

import base64
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Lock
from urllib.parse import parse_qs, urlsplit

PAYLOAD = b"0123456789abcdef" * 32768
SUBTITLE = b"1\n00:00:01,000 --> 00:00:02,000\nFixture subtitle\n"
CASES = {
    "plex": ("501", "7001", "7002"),
    "jellyfin": ("jelly-item", "jelly-primary", "jelly-alternate"),
    "emby": ("emby-item", "emby-primary", "emby-alternate"),
}
WRITES = {name: [] for name in CASES}
LOCK = Lock()
DAV_ROOT = "/dav/Movies/"
DAV_FILE = DAV_ROOT + "Cloud%20Film%202026.mkv"
DAV_AUTH = "Basic " + base64.b64encode(b"fixture:app-password").decode()
DAV_RENEWED = "Basic " + base64.b64encode(b"fixture:renewed-password").decode()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def send_data(self, data, mime, status=200):
        self.send_response(status)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if data:
            self.wfile.write(data)

    def reply(self, value, status=200):
        self.send_data(json.dumps(value).encode(), "application/json", status)

    def do_GET(self):
        self.route()

    def do_POST(self):
        self.route()

    def do_PROPFIND(self):
        self.route()

    def route(self):
        parts = urlsplit(self.path)
        if parts.path.startswith(DAV_ROOT):
            self.webdav(parts.path)
            return
        _, dialect, path = parts.path.split("/", 2)
        path = "/" + path
        item, primary, alternate = CASES[dialect]
        query = parse_qs(parts.query)
        account = dialect + "-user"
        plex = dialect == "plex"
        token_header = "X-Plex-Token" if plex else "X-Emby-Token"
        token_query = token_header if plex else "api_key"
        media = path == ("/library/parts/" + primary + "/file.mkv" if plex else "/Videos/" + item + "/stream")
        token = query.get(token_query, [None])[0] if media else self.headers.get(token_header)
        if token not in (dialect + "-valid", dialect + "-renewed"):
            self.reply({"error": "Fixture token expired or missing"}, 401)
            return
        if media and not plex and query.get("static") != ["true"]:
            self.reply({"error": "Expected original static stream"}, 400)
            return

        if self.command == "GET" and path == "/_fixture/writes":
            with LOCK:
                self.reply(WRITES[dialect])
            return
        if self.command == "GET" and media:
            self.media(dialect)
            return
        if plex and path == "/library/sections":
            self.reply({"MediaContainer": {"Directory": [{"key": "31", "type": "movie"}]}})
        elif plex and path == "/library/sections/31/all" and query.get("type") == ["1"]:
            self.reply({"MediaContainer": {"Metadata": [self.plex_item(item, primary, alternate)]}})
        elif plex and path == "/library/metadata/" + item:
            self.reply({"MediaContainer": {"Metadata": [self.plex_item(item, primary, alternate)]}})
        elif not plex and path == "/Items" and query.get("IncludeItemTypes") == ["Movie,Episode"]:
            self.reply({"Items": [{
                "Id": item, "Type": "Episode", "Name": "Episode title", "SeriesName": "Fixture series",
                "SeriesId": dialect + "-series", "ParentIndexNumber": 2, "IndexNumber": 4,
                "RunTimeTicks": 12_000_000_000, "ProviderIds": {"Tmdb": "42"}
            }]})
        elif not plex and path == ("/Users/" + account if dialect == "emby" else "/Users/Me"):
            self.reply({"Id": account})
        elif not plex and (
            (dialect == "jellyfin" and path == "/Items/" + item and query.get("userId") == [account])
            or (dialect == "emby" and path == "/Users/" + account + "/Items/" + item)
        ):
            self.reply({"RunTimeTicks": 12_000_000_000, "UserData": {
                "PlaybackPositionTicks": 6_000_000_000, "Played": False,
                "LastPlayedDate": "2024-02-01T00:00:00.123Z"
            }})
        elif not plex and path == "/Items/" + item + "/PlaybackInfo":
            self.reply({"MediaSources": [
                {"Id": primary, "MediaStreams": [
                    {"Type": "Subtitle", "Index": 3, "IsExternal": True, "Codec": "subrip", "Language": "eng"},
                    {"Type": "Subtitle", "Index": 4, "IsExternal": False, "Codec": "subrip"},
                    {"Type": "Subtitle", "Index": 5, "IsExternal": True, "Codec": "pgs"},
                ]},
                {"Id": alternate, "MediaStreams": [
                    {"Type": "Subtitle", "Index": 9, "IsExternal": True, "Codec": "subrip"}
                ]}
            ]})
        elif path == ("/library/streams/18" if plex else f"/Videos/{item}/{primary}/Subtitles/3/Stream.srt"):
            self.send_data(SUBTITLE, "application/x-subrip")
        elif plex and path == "/:/timeline" and query.get("ratingKey") == [item] and query.get("key") == ["/library/metadata/" + item]:
            if query.get("state") != ["stopped"] or query.get("duration") != ["1200000"]:
                self.reply({"error": "Unexpected Plex timeline"}, 400)
                return
            self.record(dialect, "progress:" + query["time"][0])
        elif plex and path in ("/:/scrobble", "/:/unscrobble") and query.get("key") == [item]:
            self.record(dialect, "watched" if path == "/:/scrobble" else "reset")
        elif dialect == "jellyfin" and self.command == "POST" and path == "/UserItems/" + item + "/UserData" and query.get("userId") == [account]:
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            ticks = body["PlaybackPositionTicks"]
            self.record(dialect, "watched" if body["Played"] else ("reset" if ticks == 0 else f"progress:{ticks // 10000}"))
        elif dialect == "emby" and self.command == "POST" and path == f"/Users/{account}/PlayingItems/{item}/Delete":
            self.record(dialect, "progress:" + str(int(query["PositionTicks"][0]) // 10000))
        elif dialect == "emby" and self.command == "POST" and path in (
            f"/Users/{account}/PlayedItems/{item}", f"/Users/{account}/PlayedItems/{item}/Delete"
        ):
            self.record(dialect, "reset" if path.endswith("/Delete") else "watched")
        else:
            self.reply({"error": "Unrecognized fixture route"}, 404)

    def webdav(self, path):
        if self.command == "PROPFIND":
            self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if self.headers.get("Authorization") not in (DAV_AUTH, DAV_RENEWED):
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="Cloud fixture"')
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if self.command == "PROPFIND" and path == DAV_ROOT and self.headers.get("Depth") == "1":
            listing = f'''<?xml version="1.0" encoding="utf-8"?>
<d:multistatus xmlns:d="DAV:">
  <d:response><d:href>{DAV_ROOT}</d:href><d:status>HTTP/1.1 200 OK</d:status></d:response>
  <d:response><d:href>{DAV_ROOT}Season%201/</d:href><d:status>HTTP/1.1 200 OK</d:status></d:response>
  <d:response><d:href>{DAV_FILE}</d:href><d:status>HTTP/1.1 200 OK</d:status></d:response>
  <d:response><d:href>{DAV_ROOT}readme.txt</d:href><d:status>HTTP/1.1 200 OK</d:status></d:response>
  <d:response><d:href>{DAV_ROOT}Cloud%20Film%202026.eng.srt</d:href><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
  <d:response><d:href>{DAV_ROOT}Cloud%20Film%2020260.eng.srt</d:href><d:status>HTTP/1.1 200 OK</d:status></d:response>
  <d:response><d:href>{DAV_ROOT}NoAccess.mkv</d:href><d:status>HTTP/1.1 403 Forbidden</d:status></d:response>
  <d:response><d:href>{DAV_ROOT}Folder.mkv</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
  <d:response><d:href>https://elsewhere.test/dav/Movies/Other.mkv</d:href><d:status>HTTP/1.1 200 OK</d:status></d:response>
  <d:response><d:href>{DAV_ROOT}../Traversal.mkv</d:href><d:status>HTTP/1.1 200 OK</d:status></d:response>
</d:multistatus>'''
            self.send_data(listing.encode(), "application/xml", 207)
            return
        if self.command == "GET" and path == DAV_ROOT + "Cloud%20Film%202026.eng.srt":
            self.send_data(SUBTITLE, "application/x-subrip")
            return
        if self.command == "GET" and path == DAV_FILE:
            if self.headers.get("Range") == "bytes=16-31":
                self.send_response(206)
                self.send_header("Content-Type", "video/x-matroska")
                self.send_header("Content-Length", "16")
                self.send_header("Content-Range", f"bytes 16-31/{len(PAYLOAD)}")
                self.send_header("ETag", '"fixture-media"')
                self.end_headers()
                self.wfile.write(PAYLOAD[16:32])
            elif self.headers.get("Range", "").startswith("bytes="):
                start = int(self.headers["Range"][6:].split("-")[0])
                if self.headers.get("If-Range") != '"fixture-media"' or self.headers.get("Authorization") != DAV_RENEWED:
                    self.reply({"error": "Expected fresh DAV authorization with validator"}, 400)
                    return
                payload = PAYLOAD[start:]
                self.send_response(206)
                self.send_header("Content-Type", "video/x-matroska")
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Content-Range", f"bytes {start}-{len(PAYLOAD)-1}/{len(PAYLOAD)}")
                self.send_header("ETag", '"fixture-media"')
                self.end_headers()
                self.wfile.write(payload)
            elif self.headers.get("Authorization") == DAV_RENEWED:
                self.reply({"error": "Expected resumed byte range"}, 400)
            else:
                self.media("webdav")
            return
        self.reply({"error": "Unrecognized WebDAV fixture route"}, 404)

    def record(self, dialect, action):
        with LOCK:
            WRITES[dialect].append(action)
        self.reply({})

    def plex_item(self, item, primary, alternate):
        return {
            "ratingKey": item, "title": "Fixture movie", "duration": 1_200_000,
            "viewOffset": 600_000, "viewCount": 0, "lastViewedAt": 1_706_745_600,
            "Media": [
                {"id": 801, "Part": [{"id": 901, "key": f"/library/parts/{primary}/file.mkv", "Stream": [
                    {"streamType": 3, "id": 18, "codec": "srt", "key": "/library/streams/18", "languageCode": "eng"},
                    {"streamType": 3, "id": 19, "codec": "srt"},
                    {"streamType": 3, "id": 20, "codec": "srt", "key": "//elsewhere.test/stream"},
                ]}]},
                {"id": 802, "Part": [{"id": 902, "key": f"/library/parts/{alternate}/file.mkv", "Stream": [
                    {"streamType": 3, "id": 24, "codec": "srt", "key": "/library/streams/24"}
                ]}]}
            ]
        }

    def media(self, dialect):
        chunked = dialect == "emby"
        self.send_response(200)
        self.send_header("Content-Type", "video/x-matroska")
        self.send_header("ETag", '"fixture-media"')
        if chunked:
            self.send_header("Transfer-Encoding", "chunked")
        else:
            self.send_header("Content-Length", str(len(PAYLOAD)))
        self.end_headers()
        try:
            for start in range(0, len(PAYLOAD), 65536):
                chunk = PAYLOAD[start:start + 65536]
                self.wfile.write(f"{len(chunk):X}\r\n".encode() + chunk + b"\r\n" if chunked else chunk)
                self.wfile.flush()
                time.sleep(0.09)
            if chunked:
                self.wfile.write(b"0\r\n\r\n")
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, *_):
        pass


with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
    Path(sys.argv[1]).write_text(f"http://127.0.0.1:{server.server_port}")
    server.serve_forever()
