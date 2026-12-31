#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${1:-1.0.0}"
OUT_DIR="$PWD/dist"
DMG_NAME="Mavlo-${VERSION}-AppleSilicon.dmg"
DMG_OUT="$OUT_DIR/$DMG_NAME"
SIGN_ID="${MAVLO_RELEASE_IDENTITY:-Developer ID Application}"

if [ "$SIGN_ID" = "-" ]; then
    DMG_OUT="$OUT_DIR/Mavlo-${VERSION}-LocalOnly.dmg"
    LIB_SIGN_FLAGS=(--force --sign "-")
    APP_SIGN_FLAGS=(--force --sign "-")
    echo "==> Building ad-hoc signed standalone DMG (no Apple Developer account used)."
else
    : "${MAVLO_NOTARY_PROFILE:?Signed releases require a notarytool keychain profile}"
    LIB_SIGN_FLAGS=(--force --options runtime --timestamp --sign "$SIGN_ID")
    APP_SIGN_FLAGS=(--force --options runtime --timestamp --sign "$SIGN_ID")
    if [ -f "$PWD/release.entitlements" ]; then
        APP_SIGN_FLAGS+=(--entitlements "$PWD/release.entitlements")
    fi
    echo "==> Signing with: $SIGN_ID"
fi

# 1. Build fresh Mavlo.app
MPV_DIR=${MAVLO_MPV_DIR:-"$PWD/.build/mpv"}
MAVLO_STANDALONE=1 MAVLO_VERSION="$VERSION" MAVLO_SIGNING_IDENTITY="$SIGN_ID" bash build.sh

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/Mavlo.app"
ditto --noextattr --norsrc "$(readlink Mavlo.app)" "$APP"

# 2. Bundle ffmpeg & ffprobe so end users need zero Homebrew dependencies
mkdir -p "$APP/Contents/Helpers"
for tool in ffmpeg ffprobe; do
    TOOL_SRC="$(command -v "$tool" || echo "/opt/homebrew/bin/$tool")"
    if [ ! -x "$TOOL_SRC" ]; then
        echo "Missing required helper: $tool" >&2
        exit 1
    fi
    cp -L "$TOOL_SRC" "$APP/Contents/Helpers/$tool"
    chmod 755 "$APP/Contents/Helpers/$tool"
done

# 3. Recursively bundle all non-system dylibs & rewrite Mach-O load paths
python3 - "$APP" "$MPV_DIR" <<'PY'
import glob, os, shutil, subprocess, sys
from pathlib import Path

from tools.release_notices import write_notices

app = Path(sys.argv[1])
mpv_root = Path(sys.argv[2]).resolve()
frameworks = app / "Contents/Frameworks"
frameworks.mkdir(parents=True, exist_ok=True)
SYS_PREFIXES = ("/System/", "/usr/lib/")

def otool_deps(path: Path):
    out = subprocess.check_output(["otool", "-L", str(path)], text=True)
    return [line.strip().split(" (", 1)[0] for line in out.splitlines()[1:] if line.strip()]

def otool_rpaths(path: Path):
    out = subprocess.check_output(["otool", "-l", str(path)], text=True)
    rpaths, lines = [], out.splitlines()
    for i, line in enumerate(lines):
        if "cmd LC_RPATH" in line:
            for j in range(i + 1, min(i + 6, len(lines))):
                s = lines[j].strip()
                if s.startswith("path "):
                    rpaths.append(s.split("path ", 1)[1].split(" (offset", 1)[0])
                    break
    return rpaths

def resolve_dep(dep: str, src_origin: Path, extra_rpaths):
    if dep.startswith(SYS_PREFIXES):
        return None
    if os.path.isabs(dep) and os.path.exists(dep):
        return Path(os.path.realpath(dep))
    if dep.startswith("@loader_path/"):
        cand = (src_origin.parent / dep[len("@loader_path/"):]).resolve()
        if cand.exists():
            return cand
    if dep.startswith("@rpath/"):
        rel = dep[len("@rpath/"):]
        for rp in extra_rpaths:
            base = (src_origin.parent / rp[len("@loader_path/"):]) if rp.startswith("@loader_path/") else (src_origin.parent if rp == "@loader_path" else Path(rp))
            cand = (base / rel).resolve()
            if cand.exists():
                return cand
        for search in [Path("/opt/homebrew/lib"), Path("/usr/local/lib")]:
            cand = search / rel
            if cand.exists():
                return Path(os.path.realpath(cand))
        hits = glob.glob(f"/opt/homebrew/opt/*/lib/{rel}")
        if hits:
            return Path(os.path.realpath(hits[0]))
    if dep.startswith("@executable_path/../Frameworks/"):
        cand = frameworks / dep[len("@executable_path/../Frameworks/"):]
        if cand.exists():
            return cand
    return None

roots = [
    (app / "Contents/MacOS/Mavlo", app / "Contents/MacOS/Mavlo", True),
    (frameworks / "libmpv.2.dylib", (mpv_root / "build/libmpv.2.dylib").resolve(), False),
]
for helper in ("ffmpeg", "ffprobe"):
    hp = app / "Contents/Helpers" / helper
    if hp.exists():
        real_tool = Path(os.path.realpath(shutil.which(helper) or f"/opt/homebrew/bin/{helper}"))
        roots.append((hp, real_tool, True))

queue, processed, copied_origin = list(roots), set(), {}
bundled_origins = {target: origin for target, origin, _ in roots if target.name != "Mavlo"}

while queue:
    target, src_origin, is_exe = queue.pop(0)
    t_key = str(target)
    if t_key in processed:
        continue
    processed.add(t_key)
    os.chmod(target, 0o755)
    rpaths = otool_rpaths(src_origin if src_origin.exists() else target)

    if not is_exe:
        subprocess.run(["install_name_tool", "-id", f"@rpath/{target.name}", str(target)], check=True)

    for dep in otool_deps(target):
        if dep.startswith(SYS_PREFIXES):
            continue
        if dep == "@rpath/Sparkle.framework/Versions/B/Sparkle":
            if not (frameworks / dep.removeprefix("@rpath/")).is_file():
                raise RuntimeError("Missing embedded Sparkle framework")
            continue
        base = os.path.basename(dep)
        if not is_exe and base == target.name:
            continue
        dst_lib = frameworks / base
        if not dst_lib.exists():
            real_dep = resolve_dep(dep, src_origin, rpaths)
            if not real_dep:
                print(f"WARNING: Could not resolve {dep} needed by {target.name}", file=sys.stderr)
                continue
            shutil.copy2(real_dep, dst_lib)
            os.chmod(dst_lib, 0o755)
            copied_origin[str(dst_lib)] = real_dep
            bundled_origins[dst_lib] = real_dep
            queue.append((dst_lib, real_dep, False))
        elif str(dst_lib) not in processed:
            queue.append((dst_lib, copied_origin.get(str(dst_lib), dst_lib), False))

        new_ref = f"@executable_path/../Frameworks/{base}" if is_exe else f"@loader_path/{base}"
        if dep != new_ref:
            subprocess.run(["install_name_tool", "-change", dep, new_ref, str(target)], check=True)

leaks = []
for f in [app / "Contents/MacOS/Mavlo"] + list(frameworks.glob("*.dylib")) + list((app / "Contents/Helpers").glob("*")):
    for dep in otool_deps(f):
        if dep.startswith(("/opt/homebrew", "/usr/local")):
            leaks.append((f.name, dep))

print(f"==> Bundled {len(list(frameworks.glob('*.dylib')))} frameworks into Mavlo.app/Contents/Frameworks")
if leaks:
    print("ERROR: Unbundled external library paths remain:", leaks, file=sys.stderr)
    sys.exit(1)
print("==> Verified: 0 external /opt/homebrew or /usr/local library references remain.")
write_notices(app, sorted(bundled_origins.items()), mpv_root,
              Path("hdmi.patch"), Path("scene-crop.patch"))
PY

# 4. Inside-out code signing
echo "==> Signing frameworks, helpers, and Mavlo.app..."
for dylib in "$APP"/Contents/Frameworks/*.dylib; do
    codesign "${LIB_SIGN_FLAGS[@]}" "$dylib"
done
for helper in "$APP"/Contents/Helpers/*; do
    [ -f "$helper" ] && codesign "${LIB_SIGN_FLAGS[@]}" "$helper"
done
# Re-attach freshly generated release.entitlements from build.sh
if [ "$SIGN_ID" != "-" ] && [ -f "$PWD/release.entitlements" ]; then
    APP_SIGN_FLAGS=(--force --options runtime --timestamp --entitlements "$PWD/release.entitlements" --sign "$SIGN_ID")
fi
codesign "${APP_SIGN_FLAGS[@]}" "$APP"
codesign --verify --deep --strict "$APP"

echo "==> Signature check:"
codesign -dv --verbose=2 "$APP" 2>&1 | grep -E "Identifier|Signature|Authority" || true

python3 tools/verify_release_bundle.py "$APP"

# 5. Create compressed drag-to-Applications DMG
mkdir -p "$OUT_DIR"
DMG_ROOT="$STAGE/dmg_root"
mkdir -p "$DMG_ROOT"
ditto --noextattr --norsrc "$APP" "$DMG_ROOT/Mavlo.app"
codesign --verify --deep --strict "$DMG_ROOT/Mavlo.app"
ln -s /Applications "$DMG_ROOT/Applications"

FINAL_DMG="$DMG_OUT"
DMG_OUT="$STAGE/$(basename "$FINAL_DMG")"
hdiutil create -volname "Mavlo" -srcfolder "$DMG_ROOT" -ov -format UDZO -imagekey zlib-level=9 "$DMG_OUT"

if [ "$SIGN_ID" != "-" ]; then
    echo "==> Signing DMG container..."
    codesign --force --timestamp --sign "$SIGN_ID" "$DMG_OUT"
    codesign --verify --verbose=2 "$DMG_OUT"
fi

if [ "$SIGN_ID" != "-" ]; then
    echo "==> Submitting DMG for Apple Notarization (profile: $MAVLO_NOTARY_PROFILE)..."
    xcrun notarytool submit "$DMG_OUT" --keychain-profile "$MAVLO_NOTARY_PROFILE" --no-s3-acceleration --wait
    xcrun stapler staple "$DMG_OUT"
    xcrun stapler validate "$DMG_OUT"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG_OUT"
fi
hdiutil verify "$DMG_OUT"
mv -f "$DMG_OUT" "$FINAL_DMG"
DMG_OUT="$FINAL_DMG"

echo ""
echo "==> Ready: $DMG_OUT ($(du -h "$DMG_OUT" | cut -f1))"
echo "==> SHA-256: $(shasum -a 256 "$DMG_OUT" | awk '{print $1}')"
