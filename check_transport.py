"""Validate IEC 61937 carrier framing offline without changing the audio device."""
import argparse
import json
import struct
import subprocess

parser = argparse.ArgumentParser()
parser.add_argument("media")
parser.add_argument("--track", type=int, default=0, help="zero-based audio track")
args = parser.parse_args()
track = f"a:{args.track}"
streams = json.loads(subprocess.check_output([
    "ffprobe", "-v", "error", "-select_streams", track, "-show_entries",
    "stream=codec_name,profile,sample_rate", "-of", "json", args.media
]))["streams"]
if not streams:
    parser.error("Audio track missing")
stream = streams[0]
if stream["sample_rate"] != "48000":
    parser.error("Only 48 kHz source tracks are supported")
codec = stream["codec_name"]
profile = stream.get("profile", "")
if codec == "eac3":
    formats = ("cc+3", "cd+3") if "Atmos" in profile else ("cec3",)
    rate, burst_size, data_type = 192000, 24576, 0x15
elif codec == "truehd":
    formats = ("mtc+", "mtct")
    rate, burst_size, data_type = 768000, 61440, 0x16
else:
    parser.error("Select an E-AC-3 or TrueHD track")

data = subprocess.check_output([
    "ffmpeg", "-v", "error", "-nostdin", "-i", args.media, "-map", f"0:{track}",
    "-t", "5", "-c:a", "copy", "-f", "spdif", "pipe:1"
])
if not data or len(data) % burst_size:
    raise SystemExit(f"Unexpected carrier length: {len(data)} bytes")
for offset in range(0, len(data), burst_size):
    sync1, sync2, kind, length = struct.unpack_from("<4H", data, offset)
    if (sync1, sync2, kind & 31) != (0xf872, 0x4e1f, data_type):
        raise SystemExit(f"Invalid IEC 61937 header at byte {offset}")
    if not 0 < length <= burst_size - 8:
        raise SystemExit(f"Invalid payload size at byte {offset}")
print(profile or codec, len(data) // burst_size, "bursts,", burst_size, "bytes each")
print("Candidate formats:", *formats, rate, "Hz, 2 channels")
