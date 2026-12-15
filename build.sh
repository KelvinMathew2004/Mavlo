#!/bin/bash
set -eu
cd "$(dirname "$0")"
source_dir=${DEFUSE_MPV_DIR:-"$PWD/.build/mpv"}
identity=${DEFUSE_SIGNING_IDENTITY:-"Apple Development"}
if [ ! -d "$source_dir" ]; then
    mkdir -p "$(dirname "$source_dir")"
    git clone --filter=blob:none https://github.com/mpv-player/mpv.git "$source_dir"
    git -C "$source_dir" checkout 412645e6e2cec228d6f3360e0e88f1f6bcdeddb1
fi
if ! git -C "$source_dir" apply --reverse --check "$PWD/hdmi.patch" 2>/dev/null; then
    git -C "$source_dir" apply "$PWD/hdmi.patch"
fi
export CLANG_MODULE_CACHE_PATH="$TMPDIR/DefuseModules"
if [ ! -f "$source_dir/build/build.ninja" ]; then
    meson setup "$source_dir/build" "$source_dir" -Dlibmpv=true -Dlua=luajit -Dtests=false
fi
if [ ! -e "$source_dir/build/libmpv.2.dylib" ]; then
    meson configure "$source_dir/build" -Dlibmpv=true
fi
ninja -C "$source_dir/build" -j6 libmpv.2.dylib
stage=$(mktemp -d)
app="$stage/Defuse.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources"
mkdir -p "$app/Frameworks"
cp "$source_dir/build/libmpv.2.dylib" "$app/Frameworks/"
codesign --force --sign "$identity" "$app/Frameworks/libmpv.2.dylib"
xcrun actool Defuse.icon Ratings.xcassets --compile "$app/Resources" --app-icon Defuse --platform macosx --minimum-deployment-target 27.0 --target-device mac --output-partial-info-plist "$stage/icon.plist"
clang -fobjc-arc -DGL_SILENCE_DEPRECATION -I"$source_dir/include" -c MovieView.m -o "$stage/MovieView.o"
swiftc -swift-version 5 -enable-bare-slash-regex -module-cache-path "$CLANG_MODULE_CACHE_PATH" -parse-as-library *.swift \
    -import-objc-header MovieView.h "$stage/MovieView.o" -framework OpenGL -L"$source_dir/build" -lmpv \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks -o "$app/MacOS/Defuse"
cp -R ambient "$app/Resources/"
cat > "$app/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.Defuse</string>
<key>CFBundleExecutable</key><string>Defuse</string>
<key>CFBundleName</key><string>Defuse</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSDownloadsFolderUsageDescription</key><string>Defuse reads your movie library and subtitle files in Downloads.</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
/usr/libexec/PlistBuddy -c "Merge $stage/icon.plist" "$app/Info.plist"
codesign --force --sign "$identity" "$stage/Defuse.app"
if [ -d Defuse.app ]; then
    mv Defuse.app "$stage/previous.app"
fi
ditto "$stage/Defuse.app" Defuse.app
