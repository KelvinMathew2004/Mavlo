#!/bin/bash
set -euo pipefail
if [ "$#" -gt 1 ]; then
    echo 'Usage: bash Tests/run-mac-playback-checks.sh [Dolby Vision fixture directory]' >&2
    exit 1
fi
fixtures=
if [ "$#" -eq 1 ]; then
    fixtures=$(cd "$1" && pwd)
fi
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$work/modules}"

swiftc ArtworkImageCache.swift Tests/ArtworkImageCacheTests.swift -o "$work/artwork"
"$work/artwork"
bash Tests/run-media-quality-checks.sh
bash Tests/run-audio-sync-checks.sh
for unit in Letterbox PlaybackDiagnostics TheaterSetup AccessibilityValues PlaybackGestures PlaybackShortcuts; do
    swiftc "$unit.swift" "Tests/${unit}Tests.swift" -o "$work/$unit"
    "$work/$unit"
done
swiftc TheaterSetup.swift CinemaPresets.swift Tests/CinemaPresetsTests.swift -o "$work/presets"
"$work/presets"
swiftc MovieEditions.swift SubtitlePresets.swift LibraryBackup.swift Tests/LibraryBackupTests.swift -o "$work/backup"
"$work/backup"
swiftc MovieEditions.swift SubtitlePresets.swift LibraryBackup.swift LibrarySetup.swift CloudPreferences.swift Tests/PreferenceSyncTests.swift -o "$work/preferences"
"$work/preferences"

if [ -n "$fixtures" ]; then
    bash Tests/run-playback-fixtures.sh "$fixtures/dovi-p5.mp4" "$fixtures/dovi-p7-hvce.mp4" "$fixtures/dovi-p81.mp4"
    bash Tests/run-dolby-vision-fixtures.sh "$fixtures"
else
    bash Tests/run-playback-fixtures.sh
fi
