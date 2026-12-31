#!/bin/bash
set -eu
cd "$(dirname "$0")"
source_dir=${MAVLO_MPV_DIR:-"$PWD/.build/mpv"}
identity=${MAVLO_SIGNING_IDENTITY:--}
sparkle=()
sign_flags=(--force --sign "$identity")
if [ "$identity" != "-" ]; then
    sign_flags+=(--options runtime --timestamp)
fi
if [ -n "${MAVLO_BUILD_NUMBER:-}" ]; then
    if [[ ! "$MAVLO_BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]]; then
        echo "MAVLO_BUILD_NUMBER must be a positive integer" >&2
        exit 2
    fi
    sparkle_path=$(bash setup_sparkle.sh --framework-path)
    sparkle=(-D MAVLO_SPARKLE -F "$sparkle_path" -framework Sparkle)
fi
if [ ! -d "$source_dir" ]; then
    mkdir -p "$(dirname "$source_dir")"
    git clone --filter=blob:none https://github.com/mpv-player/mpv.git "$source_dir"
    git -C "$source_dir" checkout 412645e6e2cec228d6f3360e0e88f1f6bcdeddb1
fi
for patch in hdmi.patch scene-crop.patch; do
    if ! git -C "$source_dir" apply --reverse --check "$PWD/$patch" 2>/dev/null; then
        git -C "$source_dir" apply "$PWD/$patch"
    fi
done
export CLANG_MODULE_CACHE_PATH="$TMPDIR/MavloModules"
bash tools/build-lua.sh "$PWD/.build"
lua_options=(-Dlua=lua5.2 "-Dpkg_config_path=$PWD/.build")
if [ ! -f "$source_dir/build/build.ninja" ]; then
    meson setup "$source_dir/build" "$source_dir" -Dlibmpv=true "${lua_options[@]}" -Dtests=false
else
    meson setup --reconfigure "$source_dir/build" "$source_dir" -Dlibmpv=true "${lua_options[@]}"
fi
ninja -C "$source_dir/build" -j6 libmpv.2.dylib
if otool -L "$source_dir/build/libmpv.2.dylib" | grep -qi luajit; then
    echo "Refusing to package LuaJIT in a hardened app" >&2
    exit 1
fi
stage=$(mktemp -d)
app="$stage/Mavlo.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources"
mkdir -p "$app/Frameworks"
cp .build/lua-5.2.4/doc/readme.html "$app/Resources/Lua-LICENSE.html"
cp "$source_dir/build/libmpv.2.dylib" "$app/Frameworks/"
if [ -d assets/avatars ]; then mkdir -p "$app/Resources/Avatars" && cp -f assets/avatars/*.png "$app/Resources/Avatars/" 2>/dev/null || true; fi
if [ -f Logo.png ]; then cp -f Logo.png "$app/Resources/Logo.png"; fi

if [ "$identity" = "-" ]; then
    codesign --force --sign "-" "$app/Frameworks/libmpv.2.dylib"
else
    codesign --force --options runtime --timestamp --sign "$identity" "$app/Frameworks/libmpv.2.dylib"
fi
bash DirectStream/build.sh "$app/Helpers/mavlo-direct-stream" "$app/Resources/DirectStreamNotices"
if [ "$identity" = "-" ]; then
    codesign --force --sign - "$app/Helpers/mavlo-direct-stream"
else
    codesign --force --options runtime --timestamp --sign "$identity" "$app/Helpers/mavlo-direct-stream"
fi
xcrun actool "$PWD/Mavlo.icon" "$PWD/Ratings.xcassets" "$PWD/Appearance.xcassets" \
    --compile "$app/Resources" --app-icon Mavlo --accent-color AccentColor \
    --platform macosx --minimum-deployment-target 27.0 --target-device mac --output-partial-info-plist "$stage/icon.plist"
xcrun -sdk macosx metal -c ShelfEdge.metal -o "$stage/ShelfEdge.air"
xcrun -sdk macosx metallib "$stage/ShelfEdge.air" -o "$app/Resources/default.metallib"
clang -fobjc-arc -DGL_SILENCE_DEPRECATION -I"$source_dir/include" -c MovieView.m -o "$stage/MovieView.o"
swiftc -j 5 -swift-version 5 -enable-bare-slash-regex -module-cache-path "$CLANG_MODULE_CACHE_PATH" -parse-as-library *.swift \
    ${sparkle[@]+"${sparkle[@]}"} -import-objc-header MovieView.h "$stage/MovieView.o" -framework OpenGL -framework MetalFX -L"$source_dir/build" -lmpv \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks -o "$app/MacOS/Mavlo"
cp LICENSE LICENSE-Mavlo.txt "$app/Resources/"
cp -R ambient "$app/Resources/"
cat > "$app/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.kelvinmathew.mavlo</string>
<key>CFBundleExecutable</key><string>Mavlo</string>
<key>CFBundleName</key><string>Mavlo</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSDownloadsFolderUsageDescription</key><string>Mavlo reads your movie library and subtitle files in Downloads.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>Mavlo transcribes movie audio offline on your Mac to generate subtitles.</string>
<key>NSLocalNetworkUsageDescription</key><string>Mavlo uses your local network to share a movie, connect to media servers, and find playback devices.</string>
<key>NSHighResolutionCapable</key><true/>
<key>CFBundleURLTypes</key>
<array>
  <dict>
    <key>CFBundleURLName</key><string>Mavlo URL</string>
    <key>CFBundleURLSchemes</key>
    <array><string>mavlo</string><string>defuse</string></array>
  </dict>
</array>
<key>CFBundleDocumentTypes</key>
<array>
  <dict>
    <key>CFBundleTypeName</key><string>Video File</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>Alternate</string>
    <key>CFBundleTypeExtensions</key>
    <array>
      <string>mkv</string><string>mp4</string><string>m4v</string><string>mov</string>
      <string>avi</string><string>ts</string><string>mts</string><string>m2ts</string>
      <string>webm</string><string>mpg</string><string>mpeg</string><string>wmv</string>
      <string>flv</string><string>vob</string><string>ogv</string><string>mxf</string>
      <string>3gp</string><string>iso</string><string>img</string><string>dsf</string><string>dff</string>
      <string>m3u</string><string>m3u8</string><string>pls</string>
    </array>
    <key>LSItemContentTypes</key>
    <array>
      <string>public.movie</string><string>public.mpeg-4</string><string>com.apple.quicktime-movie</string>
    </array>
  </dict>
</array>
</dict></plist>
PLIST
/usr/libexec/PlistBuddy -c "Merge $stage/icon.plist" "$app/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string ${MAVLO_VERSION:-1.0.0}" "$app/Info.plist" 2>/dev/null || /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${MAVLO_VERSION:-1.0.0}" "$app/Info.plist"
if [ -n "${MAVLO_BUILD_NUMBER:-}" ]; then
    framework="$app/Frameworks/Sparkle.framework"
    ditto --noextattr --norsrc "$sparkle_path/Sparkle.framework" "$framework"
    rm -rf "$framework/Versions/B/XPCServices" "$framework/XPCServices"
    codesign "${sign_flags[@]}" "$framework/Versions/B/Autoupdate"
    codesign "${sign_flags[@]}" "$framework/Versions/B/Updater.app"
    codesign "${sign_flags[@]}" "$framework"
    cp "$sparkle_path/LICENSE" "$app/Resources/Sparkle-LICENSE.txt"
    python3 - "$app/Info.plist" "$MAVLO_BUILD_NUMBER" <<'SPARKLE_PLIST'
import base64
import plistlib
import sys
from pathlib import Path

plist, number = Path(sys.argv[1]), sys.argv[2]
public_key = Path("sparkle-public-key.txt").read_text().strip()
if len(base64.b64decode(public_key, validate=True)) != 32:
    sys.exit("Invalid Sparkle public key")
info = plistlib.loads(plist.read_bytes())
info.update(CFBundleVersion=number, LSMinimumSystemVersion="27.0",
            SUFeedURL="https://raw.githubusercontent.com/KelvinMathew2004/Mavlo/main/appcast.xml",
            SUPublicEDKey=public_key, SUEnableAutomaticChecks=True,
            SUAutomaticallyUpdate=False, SUAllowsAutomaticUpdates=False,
            SUAllowsPackageUpdates=False, SUVerifyUpdateBeforeExtraction=True,
            SURequireSignedFeed=True, SURequireFeedBundleIdentifier=True)
plist.write_bytes(plistlib.dumps(info))
SPARKLE_PLIST
fi
# Auto-detect provisioning profile & generate matching release.entitlements
python3 - "$PWD" "$app" <<'ENT_PY'
import glob, os, plistlib, shutil, subprocess, sys
from pathlib import Path

repo = Path(sys.argv[1])
app_contents = Path(sys.argv[2])
# Loose development builds link unsigned Homebrew dependencies.
ent = {} if os.environ.get("MAVLO_STANDALONE") == "1" else {
    "com.apple.security.cs.disable-library-validation": True,
}
profiles = sorted(glob.glob(str(repo / "*.provisionprofile")))
embedded = False
for prof in profiles:
    try:
        raw = subprocess.check_output(["security", "cms", "-D", "-i", prof], stderr=subprocess.DEVNULL)
        pl = plistlib.loads(raw)
        pe = pl.get("Entitlements", {})
        app_id = pe.get("com.apple.application-identifier") or pe.get("application-identifier") or ""
        if app_id.endswith(".com.kelvinmathew.mavlo"):
            shutil.copy2(prof, app_contents / "embedded.provisionprofile")
            ent["com.apple.application-identifier"] = app_id
            if "com.apple.developer.team-identifier" in pe:
                ent["com.apple.developer.team-identifier"] = pe["com.apple.developer.team-identifier"]
            ent["keychain-access-groups"] = [app_id]
            if pe.get("com.apple.developer.group-session"):
                ent["com.apple.developer.group-session"] = True
            embedded = True
            print(f"==> Embedded provisioning profile: {os.path.basename(prof)} (SharePlay + Data Protection Keychain enabled)")
            break
    except Exception:
        continue
if not embedded:
    print("==> No matching *.provisionprofile found (Hardened Runtime + Login Keychain active; drop .provisionprofile here and rebuild for SharePlay).")
with open(repo / "release.entitlements", "wb") as f:
    plistlib.dump(ent, f)
ENT_PY
if [ "$identity" = "-" ]; then
    codesign --force --sign "-" "$stage/Mavlo.app"
else
    codesign --force --options runtime --timestamp --entitlements "$PWD/release.entitlements" --sign "$identity" "$stage/Mavlo.app"
fi
# File Provider can attach FinderInfo to .app bundles even in pinned folders.
# Keep each checkout's signed output local and preserve the project launch path.
output="$HOME/Library/Developer/Mavlo/$(printf '%s' "$PWD" | shasum -a 256 | cut -c1-16)"
mkdir -p "$output"
new=$(mktemp -d "$output/build.XXXXXXXX")
ditto --noextattr --norsrc "$stage/Mavlo.app" "$new/Mavlo.app"
codesign --verify --deep --strict "$new/Mavlo.app"
if [ -e "$output/Mavlo.app" ]; then
    mv "$output/Mavlo.app" "$stage/previous-local.app"
fi
mv "$new/Mavlo.app" "$output/Mavlo.app"
rmdir "$new"
if [ -L Mavlo.app ]; then
    unlink Mavlo.app
elif [ -d Mavlo.app ]; then
    mv Mavlo.app "$stage/previous.app"
fi
ln -s "$output/Mavlo.app" Mavlo.app
