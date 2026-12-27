#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mpv_dir=${MAVLO_MPV_DIR:-"$PWD/.build/mpv"}
mpv_dir=$(cd "$mpv_dir" 2>/dev/null && pwd) || {
    echo "Build libmpv with build.sh first, or set MAVLO_MPV_DIR." >&2
    exit 1
}
if [ ! -f "$mpv_dir/build/libmpv.2.dylib" ]; then
    echo "Build libmpv with build.sh first." >&2
    exit 1
fi

tmp=$(mktemp -d)
fixture_pid=
cleanup() {
    if [ -n "$fixture_pid" ]; then
        kill "$fixture_pid" 2>/dev/null || true
        wait "$fixture_pid" 2>/dev/null || true
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT
xcrun clang -fobjc-arc -DGL_SILENCE_DEPRECATION -I"$mpv_dir/include" -c MovieView.m -o "$tmp/MovieView.o"
# Compile the real application clients without launching the application.
swiftc -swift-version 5 -enable-bare-slash-regex -parse-as-library -D MAVLO_SERVER_COMPATIBILITY_TESTS \
    -module-cache-path "${CLANG_MODULE_CACHE_PATH:-$tmp/modules}" ./*.swift Tests/ServerCompatibilityTests.swift \
    -import-objc-header MovieView.h "$tmp/MovieView.o" -framework OpenGL -framework MetalFX -L"$mpv_dir/build" -lmpv \
    -Xlinker -rpath -Xlinker "$mpv_dir/build" -o "$tmp/checks"

python3 Tests/ServerCompatibilityFixture.py "$tmp/endpoint" &
fixture_pid=$!
for attempt in {1..100}; do
    if [ -s "$tmp/endpoint" ]; then break; fi
    sleep 0.05
done
if [ ! -s "$tmp/endpoint" ]; then
    echo "The loopback compatibility fixture failed to start." >&2
    exit 1
fi
"$tmp/checks" "$(cat "$tmp/endpoint")" "$tmp/data"
