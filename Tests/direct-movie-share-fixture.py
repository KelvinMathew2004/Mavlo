"""Exercise two real WebRTC helpers and Mavlo's patched libmpv on a synthetic movie."""
import json
import queue
import secrets
import subprocess
import sys
import threading
import urllib.error
import urllib.request
from pathlib import Path

helper, file, probe, *flags = sys.argv[1:]
movie = Path(file)


class Peer:
    def __init__(self, start):
        self.proc = subprocess.Popen([helper, *flags], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        self.events = queue.Queue()
        self.queued = {}
        threading.Thread(target=self.read, daemon=True).start()
        self.send(dict(start, kind="start"))

    def read(self):
        for line in self.proc.stdout:
            self.events.put(json.loads(line))
        self.events.put({"kind": "exited"})

    def send(self, value):
        self.proc.stdin.write(json.dumps(value) + "\n")
        self.proc.stdin.flush()

    def wait(self, kind, seconds=18):
        if kind in self.queued:
            return self.queued.pop(kind)
        while True:
            value = self.events.get(timeout=seconds)
            if value["kind"] == kind:
                return value
            if value["kind"] in {"failed", "exited"}:
                raise RuntimeError(f"Peer stopped while waiting for {kind}")
            self.queued[value["kind"]] = value

    def close(self):
        self.proc.stdin.close()
        try:
            self.proc.wait(5)
        except subprocess.TimeoutExpired:
            self.proc.terminate()
            self.proc.wait(5)


initial = {"title": "Direct fixture", "time": 3, "paused": True, "speed": 1}
secret = secrets.token_hex(32)
host = Peer({"role": "host", "path": str(movie), "state": initial})
guest = Peer({"role": "guest", "key": secret, "format": movie.suffix[1:]})
try:
    endpoint = guest.wait("listener")
    offer = guest.wait("description")
    assert " typ relay" not in offer["sdp"]
    host.send(offer)
    answer = host.wait("description")
    assert " typ relay" not in answer["sdp"]
    guest.send(answer)
    host.wait("connected", 24)
    guest.wait("connected", 24)
    if " typ srflx" in offer["sdp"] and " typ srflx" in answer["sdp"]:
        print("PASS: free STUN returned public-side candidates to both peers")
    else:
        print("PASS: a direct WebRTC candidate pair connected")

    root = f'http://127.0.0.1:{endpoint["port"]}'
    media = f"{root}/{secret}/movie{movie.suffix}"

    def fetch(url, method="GET", headers=None):
        request = urllib.request.Request(url, headers=headers or {}, method=method)
        with urllib.request.urlopen(request, timeout=12) as result:
            return result.status, result.headers, result.read()

    assert fetch(media, "HEAD")[1]["Content-Length"] == str(movie.stat().st_size)
    status, _, data = fetch(media, headers={"Range": "bytes=40-196607"})
    assert status == 206 and data == movie.read_bytes()[40:196608]
    try:
        fetch(media, headers={"Range": f"bytes={movie.stat().st_size}-"})
    except urllib.error.HTTPError as error:
        assert error.code == 416 and error.headers["Content-Range"] == f"bytes */{movie.stat().st_size}"
    else:
        raise AssertionError("Invalid range returned content")
    assert fetch(media)[2] == movie.read_bytes()
    assert json.loads(fetch(f"{root}/{secret}/state")[2]) == initial
    changed = dict(initial, time=9, paused=False, speed=1.25)
    host.send({"kind": "state", "state": changed})
    for _ in range(20):
        if json.loads(fetch(f"{root}/{secret}/state")[2]) == changed:
            break
    else:
        raise AssertionError("Host playback state did not reach the guest")
    wrong = f"{root}/{secrets.token_hex(32)}/movie{movie.suffix}"
    try:
        fetch(wrong)
    except urllib.error.HTTPError as error:
        assert error.code == 404
    else:
        raise AssertionError("The local player capability was not validated")
    result = subprocess.run([probe, media], timeout=40)
    if result.returncode:
        raise RuntimeError("libmpv could not open or seek the direct stream")
    print("PASS: both endpoints preserve original bytes, range seeks, codecs and host playback state")
finally:
    host.close()
    guest.close()

try:
    fetch(media)
except OSError:
    print("PASS: stopping the session revoked the local player URL")
else:
    raise AssertionError("The stopped player gateway was still listening")
