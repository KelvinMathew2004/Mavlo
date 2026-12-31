#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

publish=false
if [ "${1:-}" = --publish ]; then
    publish=true
    shift
fi
version=${1:?Usage: bash release.sh [--publish] <version> <build_number> [release_notes]}
build=${2:?Missing Sparkle build number}
notes=${3:-Mavlo $version}
if [ "$#" -gt 3 ] || [[ ! "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] ||
   [[ ! "$build" =~ ^[1-9][0-9]{0,8}$ ]]; then
    echo 'Use a three-part version and a positive build number of up to nine digits.' >&2
    exit 2
fi
: "${MAVLO_NOTARY_PROFILE:?Set MAVLO_NOTARY_PROFILE to the Developer ID notarization profile}"
if [ "${MAVLO_RELEASE_IDENTITY:-}" = "-" ]; then
    echo 'Sparkle release archives require Developer ID signing.' >&2
    exit 2
fi

repo=KelvinMathew2004/Mavlo
tag="v$version"
releases="$PWD/.releases"
commit=$(git rev-parse HEAD)
source="$PWD/dist/Mavlo-$version-Source.tar.gz"
if "$publish"; then
    git fetch origin main --tags
    if [ "$(git branch --show-current)" != main ] ||
       [ -n "$(git status --porcelain)" ] ||
       ! git merge-base --is-ancestor origin/main HEAD; then
        echo 'Publish from a clean main branch that includes origin/main.' >&2
        exit 1
    fi
    if gh release view "$tag" --repo "$repo" >/dev/null 2>&1; then
        echo "$tag already has a GitHub release. Use its draft if publication was interrupted." >&2
        exit 1
    fi
    latest=$(gh release view --repo "$repo" --json tagName --jq .tagName)
    python3 - "$version" "$latest" <<'PY'
import sys
def version_parts(tag):
    return tuple(map(int, tag.removeprefix("v").split(".")))
if version_parts(sys.argv[1]) <= version_parts(sys.argv[2]):
    sys.exit("Release version must exceed the latest GitHub release.")
PY
    test -s "$source" || { echo "Missing corresponding source bundle: $source" >&2; exit 1; }
    if ! archived_commit=$(tar -xOf "$source" "./Mavlo-$version.tar.gz" | gzip -dc | {
        result=0
        git get-tar-commit-id || result=$?
        cat >/dev/null
        exit "$result"
    }) || [ "$archived_commit" != "$commit" ]; then
        echo "The source bundle does not contain a git archive of $commit." >&2
        exit 1
    fi
fi

sparkle=$(bash setup_sparkle.sh --framework-path)
public_key=$("$sparkle/bin/generate_keys" --account mavlo -p)
if [ "$public_key" != "$(cat sparkle-public-key.txt)" ]; then
    echo 'The Keychain signing key does not match the public key in Mavlo.' >&2
    exit 1
fi
python3 - "$build" <<'PY'
import sys
import xml.etree.ElementTree as ET
namespace = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
feed = ET.parse("appcast.xml")
for item in feed.findall("./channel/item/sparkle:version", namespace):
    if int(sys.argv[1]) <= int(item.text):
        sys.exit("Build number must exceed every build in the current appcast.")
PY

mkdir -p "$releases/history"
# File Provider can add FinderInfo to app bundles staged inside the checkout.
work=$(mktemp -d "${TMPDIR:-/tmp}/mavlo-sparkle-release.XXXXXXXX")
mounted=false
cleanup() {
    if "$mounted"; then hdiutil detach "$work/mount" >/dev/null || return; fi
    rm -rf "$work"
}
trap cleanup EXIT

MAVLO_BUILD_NUMBER="$build" bash release_dmg.sh "$version"
dmg="$PWD/dist/Mavlo-$version-AppleSilicon.dmg"
mkdir "$work/mount" "$work/archives"
hdiutil attach -readonly -nobrowse -mountpoint "$work/mount" "$dmg" >/dev/null
mounted=true
app="$work/Mavlo.app"
ditto --noextattr --norsrc "$work/mount/Mavlo.app" "$app"
hdiutil detach "$work/mount" >/dev/null
mounted=false

archive="Mavlo-$version.zip"
# A DMG submission usually makes its enclosed app's ticket available separately.
if ! xcrun stapler staple "$app"; then
    ditto -c -k --sequesterRsrc --keepParent "$app" "$work/submission.zip"
    xcrun notarytool submit "$work/submission.zip" --keychain-profile "$MAVLO_NOTARY_PROFILE" --no-s3-acceleration --wait
    xcrun stapler staple "$app"
fi
xcrun stapler validate "$app"
codesign --verify --deep --strict "$app"
spctl --assess --type execute --verbose=2 "$app"
ditto -c -k --sequesterRsrc --keepParent "$app" "$work/archives/$archive"
printf '%s\n' "$notes" > "$work/archives/${archive%.zip}.md"
cp appcast.xml "$work/archives/appcast.xml"
shopt -s nullglob
for older_archive in "$releases/history/"*.zip; do
    if [ "${older_archive##*/}" != "$archive" ]; then
        ln "$older_archive" "$work/archives/"
    fi
done

prefix="https://github.com/$repo/releases/download/$tag/"
"$sparkle/bin/generate_appcast" --account mavlo --versions "$build" \
    --maximum-versions 1 --maximum-deltas 3 --embed-release-notes \
    --link "https://github.com/$repo/releases/tag/$tag" --download-url-prefix "$prefix" "$work/archives"
assets=( "$work/archives/$archive" "$work/archives/"*.delta )
"$sparkle/bin/sign_update" --account mavlo --verify "$work/archives/appcast.xml"
python3 tools/verify_sparkle_release.py "$work/archives" "$version" "$build" "$prefix" "$sparkle/bin/sign_update"

# Keep each prepared archive and its signed feed together, including on a retry.
final=$(mktemp -d "$releases/$tag-$build.XXXXXXXX")
cp "$work/archives/appcast.xml" "${assets[@]}" "$final/"
if ! "$publish"; then
    printf 'Prepared notarized DMG and Sparkle assets in %s\n' "$final"
    exit 0
fi

if ! git rev-parse --verify --quiet "refs/tags/$tag" >/dev/null; then
    git tag -a "$tag" -m "Mavlo $version" "$commit"
fi
test "$(git rev-list -n 1 "$tag")" = "$commit"
git push --atomic origin main "refs/tags/$tag"
published_assets=( "$dmg" "$source" "$final/$archive" "$final/"*.delta )
gh release create "$tag" "${published_assets[@]}" --repo "$repo" --verify-tag --draft \
    --title "Mavlo $tag" --notes "$notes"
release_id=$(gh release view "$tag" --repo "$repo" --json databaseId --jq .databaseId)
gh api "repos/$repo/releases/$release_id" > "$work/release.json"
python3 - "$work/release.json" "${published_assets[@]}" <<'PY'
import hashlib
import json
import sys
from pathlib import Path
release = json.loads(Path(sys.argv[1]).read_bytes())
assets = {asset["name"]: asset for asset in release["assets"]}
for filename in sys.argv[2:]:
    path = Path(filename)
    with path.open("rb") as stream:
        digest = "sha256:" + hashlib.file_digest(stream, "sha256").hexdigest()
    asset = assets[path.name]
    if asset["state"] != "uploaded" or asset["digest"] != digest:
        sys.exit(f"GitHub upload verification failed: {path.name}")
PY
gh release edit "$tag" --repo "$repo" --draft=false --latest
cp "$final/appcast.xml" appcast.xml
git add -- appcast.xml
git commit -m "Publish Sparkle feed for $tag"
git push origin main
cp "$final/$archive" "$releases/history/"
