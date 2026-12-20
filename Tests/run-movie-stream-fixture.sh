#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mpv_dir=${MAVLO_MPV_DIR:-"$PWD/.build/mpv"}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

ffmpeg -v error -f lavfi -i 'testsrc2=size=320x180:rate=24:duration=12' \
    -f lavfi -i 'sine=frequency=440:sample_rate=48000:duration=12' \
    -c:v libx264 -g 24 -crf 14 -pix_fmt yuv420p -c:a pcm_s16le "$work/fixture.mkv"
clang -Wall -Wextra -Werror -I"$mpv_dir/include" Tests/MovieStreamProbe.c \
    -L"$mpv_dir/build" -lmpv -Wl,-rpath,"$mpv_dir/build" -o "$work/player"
swiftc -swift-version 5 -module-cache-path "${CLANG_MODULE_CACHE_PATH:-$work/modules}" -parse-as-library \
    MovieStreamInvite.swift MovieStreamServer.swift MovieStreamSession.swift CouchRemoteProtocol.swift \
    Tests/MovieStreamFixtureTests.swift -o "$work/fixture"
"$work/fixture" "$work/fixture.mkv" "$work/player"
