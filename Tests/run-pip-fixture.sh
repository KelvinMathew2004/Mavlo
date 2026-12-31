#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mpv_dir=${MAVLO_MPV_DIR:-"$PWD/.build/mpv"}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fixtures=()
for size in 640x480 640x360 860x360; do
    fixture="$work/$size.mp4"
    ffmpeg -v error -f lavfi -i "color=c=lime:size=${size}:rate=24:duration=120" -c:v libx264 -pix_fmt yuv420p "$fixture"
    fixtures+=("$fixture")
done
mkdir -p "$work/PiPFixture.app/Contents/MacOS"
cat > "$work/PiPFixture.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.Mavlo.PiPFixture</string>
<key>CFBundleExecutable</key><string>PiPFixture</string>
<key>CFBundleName</key><string>Mavlo PiP Fixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
xcrun clang -fobjc-arc -DGL_SILENCE_DEPRECATION -I"$mpv_dir/include" -c MovieView.m -o "$work/MovieView.o"
swiftc -swift-version 5 -enable-bare-slash-regex -parse-as-library -D MAVLO_SERVER_COMPATIBILITY_TESTS \
    -module-cache-path "${CLANG_MODULE_CACHE_PATH:-$work/modules}" ./*.swift Tests/PiPFixtureTests.swift \
    -import-objc-header MovieView.h "$work/MovieView.o" -framework OpenGL -framework MetalFX -L"$mpv_dir/build" -lmpv \
    -Xlinker -rpath -Xlinker "$mpv_dir/build" -o "$work/PiPFixture.app/Contents/MacOS/PiPFixture"
codesign --force --sign - "$work/PiPFixture.app"
"$work/PiPFixture.app/Contents/MacOS/PiPFixture" "${fixtures[@]}"
