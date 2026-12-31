#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
ffmpeg=$(command -v ffmpeg)
ffmpeg -v error -f lavfi -i 'testsrc2=size=160x90:rate=24:duration=2' -f lavfi -i 'sine=frequency=440:duration=2' -c:v mpeg4 -c:a pcm_s16le "$work/valid.mkv"
printf 'corrupt media' > "$work/corrupt.mkv"
swiftc MediaIntegrityCheck.swift Tests/MediaIntegrityTests.swift -o "$work/integrity"
"$work/integrity" "$work/valid.mkv" "$work/corrupt.mkv" "$ffmpeg"
swiftc DialogueEnhancement.swift Tests/DialogueEnhancementTests.swift -o "$work/dialogue"
"$work/dialogue"
for spec in 'stereo 2' '5.1 6' '5.1(side) 6' '7.1 8'; do
    read -r layout channels <<< "$spec"
    filter=$("$work/dialogue" "$layout" "$channels" | tail -n 1)
    ffmpeg -v error -f lavfi -i "anullsrc=channel_layout=$layout:sample_rate=48000" -t 0.1 -af "$filter" -f null -
done
echo 'FFmpeg accepted dialogue filters for stereo, 5.1, 5.1(side), and 7.1'
filter=$("$work/dialogue" '5.1' 6 | tail -n 1)
ffmpeg -v error -f lavfi -i 'aevalsrc=0.1|0.1|0.1|0.1|0.1|0.1:c=5.1:d=0.1:s=48000' -af "$filter" -f f32le "$work/center-test"
python3 - "$work/center-test" <<'CHECK'
import struct
import sys
with open(sys.argv[1], "rb") as stream:
    channels = struct.unpack("<6f", stream.read(24))
assert abs(channels[2] - 0.1) < 0.001
assert all(abs(gain - 0.05012) < 0.001 for index, gain in enumerate(channels) if index != 2)
print("Center-channel boost preserves the center level and reduces the other channels by 6 dB")
CHECK
swiftc MovieEditions.swift SubtitlePresets.swift LibraryBackup.swift Tests/SubtitlePresetsTests.swift -o "$work/presets"
"$work/presets"
swiftc MovieEditions.swift SubtitlePresets.swift LibraryBackup.swift LibraryCollections.swift Tests/LibraryCollectionsTests.swift -o "$work/collections"
"$work/collections"
swiftc PreferredLanguage.swift Tests/PreferredLanguageTests.swift -o "$work/languages"
"$work/languages"
swiftc TraktWatchReconciliation.swift Tests/TraktWatchReconciliationTests.swift -o "$work/trakt-removal"
"$work/trakt-removal"
swiftc PreferredLanguage.swift SubtitleTrackMetadata.swift Tests/SubtitleTrackMetadataTests.swift -o "$work/subtitle-metadata"
"$work/subtitle-metadata"
swiftc PlaybackPlaylists.swift Tests/PlaybackPlaylistTests.swift -o "$work/playlists"
"$work/playlists"
swiftc PlaybackEndEstimate.swift Tests/PlaybackEndEstimateTests.swift -o "$work/end-estimate"
"$work/end-estimate"
swiftc MediaExport.swift Tests/MediaExportTests.swift -o "$work/media-export"
"$work/media-export" "$work/valid.mkv" "$ffmpeg"
ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$work/export.mkv" | grep -qx mpeg4
ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of csv=p=0 "$work/export.m4a" | grep -qx aac
swiftc PlaybackHUDLayout.swift Tests/PlaybackHUDLayoutTests.swift -o "$work/hud-layout"
"$work/hud-layout"
swiftc PlaybackVolumeBoost.swift Tests/PlaybackVolumeBoostTests.swift -o "$work/volume-boost"
boost_filter=$("$work/volume-boost")
"$ffmpeg" -v error -f lavfi -i 'aevalsrc=0.1|0.8:c=stereo:d=0.1:s=48000' -af "$boost_filter" -f f32le "$work/boost-samples"
python3 - "$work/boost-samples" <<'CHECK'
import struct
import sys
with open(sys.argv[1], "rb") as stream:
    data = stream.read()
frames = list(struct.iter_unpack("<2f", data))
assert len(frames) == 4800
assert max(abs(right) for _, right in frames) <= 0.951
assert 0.94 < frames[2400][1] < 0.951
assert 0.117 < frames[2400][0] < 0.12
print("Volume Boost limits peaks, preserves the channel balance, and adds no uncompensated frames")
CHECK

swiftc LiveLetterbox.swift Tests/LiveLetterboxTests.swift -o "$work/live-letterbox"
"$work/live-letterbox"
"$ffmpeg" -v error -f lavfi -i 'testsrc2=size=640x360:rate=24:duration=24' \
    -vf "drawbox=y=0:w=iw:h=46:c=black:t=fill:enable='lt(t,12)',drawbox=y=314:w=iw:h=46:c=black:t=fill:enable='lt(t,12)',drawbox=x=0:w=80:h=ih:c=black:t=fill:enable='gte(t,20)',drawbox=x=560:w=80:h=ih:c=black:t=fill:enable='gte(t,20)'" \
    -c:v libx264 -g 24 -keyint_min 24 -sc_threshold 0 "$work/variable-crop.mkv"
"$ffmpeg" -v error -skip_frame nokey -i "$work/variable-crop.mkv" \
    -vf 'cropdetect=limit=0.094:round=2:skip=0:reset=1,metadata=mode=print:file=-' -f null - > "$work/crop-metadata"
swiftc LiveLetterbox.swift MovieCropTimeline.swift MovieSceneCropMap.swift MovieCacheRetention.swift Tests/MovieCropTimelineTests.swift -o "$work/crop-timeline"
"$work/crop-timeline" "$work/variable-crop.mkv" "$work/crop-metadata"

swiftc MovieTrashTarget.swift Tests/MovieTrashTargetTests.swift -o "$work/movie-trash"
"$work/movie-trash"

swiftc SubtitlePresets.swift Tests/PiPSubtitleSizingTests.swift -o "$work/pip-subtitle-sizing"
"$work/pip-subtitle-sizing"
