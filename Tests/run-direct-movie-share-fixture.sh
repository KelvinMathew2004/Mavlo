#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mpv_dir=${MAVLO_MPV_DIR:-"$PWD/.build/mpv"}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
helper=${MAVLO_RTC_HELPER:-"$work/mavlo-direct-stream"}
if [ -z "${MAVLO_RTC_HELPER:-}" ]; then bash DirectStream/build.sh "$helper"; fi
ffmpeg -v error -f lavfi -i 'testsrc2=size=320x180:rate=24:duration=12' \
    -f lavfi -i 'sine=frequency=440:sample_rate=48000:duration=12' \
    -c:v libx264 -g 24 -crf 14 -pix_fmt yuv420p -c:a pcm_s16le "$work/fixture.mkv"
clang -Wall -Wextra -Werror -I"$mpv_dir/include" Tests/MovieStreamProbe.c \
    -L"$mpv_dir/build" -lmpv -Wl,-rpath,"$mpv_dir/build" -o "$work/player"
python3 Tests/direct-movie-share-fixture.py "$helper" "$work/fixture.mkv" "$work/player" "$@"
