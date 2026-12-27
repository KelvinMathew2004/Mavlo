#!/bin/bash
set -euo pipefail
if [ "$#" -ne 1 ]; then
    echo 'Usage: bash Tests/run-dolby-vision-fixtures.sh <fixture-directory>' >&2
    exit 1
fi
fixtures=$(cd "$1" && pwd)
cd "$(dirname "$0")/.."
mpv_dir=${MAVLO_MPV_DIR:-"$PWD/.build/mpv"}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for file in dovi-p5.mp4 dovi-p7.mp4 dovi-p7-hvce.mp4 dovi-p81.mp4 dv84.mov; do
    test -f "$fixtures/$file" || { echo "Missing fixture: $file" >&2; exit 1; }
done
mkdir -p "$work/DolbyFixture.app/Contents/MacOS"
cat > "$work/DolbyFixture.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.Mavlo.DolbyFixture</string>
<key>CFBundleExecutable</key><string>DolbyFixture</string>
<key>CFBundleName</key><string>Mavlo Dolby Vision Fixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
xcrun clang -fobjc-arc -DGL_SILENCE_DEPRECATION -I"$mpv_dir/include" -c MovieView.m -o "$work/MovieView.o"
swiftc -swift-version 5 -enable-bare-slash-regex -parse-as-library -D MAVLO_SERVER_COMPATIBILITY_TESTS \
    -module-cache-path "${CLANG_MODULE_CACHE_PATH:-$work/modules}" ./*.swift Tests/DolbyVisionFixtureTests.swift \
    -import-objc-header MovieView.h "$work/MovieView.o" -framework OpenGL -framework MetalFX -L"$mpv_dir/build" -lmpv \
    -Xlinker -rpath -Xlinker "$mpv_dir/build" -o "$work/DolbyFixture.app/Contents/MacOS/DolbyFixture"
codesign --force --sign - "$work/DolbyFixture.app"
"$work/DolbyFixture.app/Contents/MacOS/DolbyFixture" "$fixtures/dovi-p5.mp4" "$fixtures/dovi-p7.mp4" \
    "$fixtures/dovi-p7-hvce.mp4" "$fixtures/dovi-p81.mp4" "$fixtures/dv84.mov"
