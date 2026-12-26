#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
ffmpeg=$(command -v ffmpeg)
swiftc AudioSyncCalibration.swift Tests/AudioSyncCalibrationTests.swift -o "$work/checks"
clip=$("$work/checks" "$work" "$ffmpeg")
ffmpeg -v error -i "$clip" -an -vf "crop=8:8,scale=1:1,format=gray" -f rawvideo "$work/video"
ffmpeg -v error -i "$clip" -vn -ac 1 -f s16le "$work/audio"
python3 - "$work" <<'PY'
from pathlib import Path
import array
import sys

folder = Path(sys.argv[1])
video = (folder / "video").read_bytes()
audio = array.array("h")
audio.frombytes((folder / "audio").read_bytes())
if sys.byteorder != "little":
    audio.byteswap()

assert len(video) == 12 * 24
assert len(audio) == 12 * 48000
flashes = [i / 24 for i, value in enumerate(video) if value > 200 and (i == 0 or video[i - 1] <= 200)]
tone = [max(abs(s) for s in audio[i:i + 240]) > 250 for i in range(0, len(audio), 240)]
beeps = [i / 200 for i, loud in enumerate(tone) if loud and (i == 0 or not tone[i - 1])]
assert flashes == [1, 3, 5, 7, 9, 11], flashes
assert len(beeps) == len(flashes), beeps
assert all(abs(beep - flash) <= 0.01 for beep, flash in zip(beeps, flashes)), (flashes, beeps)
assert max(abs(s) for s in audio) < 4096
print("Audio sync test: all six flashes align with their PCM tones within 10 ms")
PY

swiftc SpatialAudioSync.swift Tests/SpatialAudioSyncTests.swift -o "$work/spatial-sync"
"$work/spatial-sync"
