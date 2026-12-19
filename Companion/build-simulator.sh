#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
platform=${1:-tvos}
case "$platform" in
    tvos) sdk=appletvsimulator; target=arm64-apple-tvos27.0-simulator; family=3; bundle_platform=AppleTVSimulator ;;
    ios) sdk=iphonesimulator; target=arm64-apple-ios27.0-simulator; family='1,2'; bundle_platform=iPhoneSimulator ;;
    *) echo 'Usage: bash Companion/build-simulator.sh [tvos|ios]' >&2; exit 1 ;;
esac
output="${MAVLO_COMPANION_OUTPUT:-$PWD/../.build/companion-$platform}"
app="$output/MavloCompanion.app"
mkdir -p "$app"
xcrun --sdk "$sdk" swiftc -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" -target "$target" \
    -parse-as-library ../PlaybackResume.swift MediaAddress.swift MavloCompanion.swift -o "$app/MavloCompanion"
python3 - "$app" "$family" "$bundle_platform" <<'PY'
import plistlib, sys
from pathlib import Path
app, family, platform = sys.argv[1:]
info = {"CFBundleDisplayName": "Mavlo Companion", "CFBundleExecutable": "MavloCompanion",
        "CFBundleIdentifier": "local.Mavlo.Companion", "CFBundleName": "MavloCompanion",
        "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "0.1", "CFBundleVersion": "1",
        "MinimumOSVersion": "27.0", "CFBundleSupportedPlatforms": [platform],
        "UIDeviceFamily": [int(value) for value in family.split(",")], "UILaunchScreen": {}}
with (Path(app) / "Info.plist").open("wb") as stream:
    plistlib.dump(info, stream)
PY
codesign --force --sign - "$app"
codesign --verify --strict "$app"
echo "Simulator app: $app"
