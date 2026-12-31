#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

version=2.11.1
checksum=d1ab0b72bb04127d1bc3c530a65521a69399149c772d18937e4b5a18a73ade98
destination="$PWD/.build/sparkle/$version"
if [ ! -f "$destination/.verified-$checksum" ]; then
    mkdir -p "$PWD/.build/sparkle"
    stage=$(mktemp -d "$PWD/.build/sparkle/download.XXXXXXXX")
    trap 'rm -rf "$stage"' EXIT
    archive="Sparkle-$version.tar.xz"
    curl --fail --location --retry 3 --silent --show-error \
        "https://github.com/sparkle-project/Sparkle/releases/download/$version/$archive" -o "$stage/$archive"
    (cd "$stage" && printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c >&2)
    mkdir "$stage/extracted"
    tar -xf "$stage/$archive" -C "$stage/extracted"
    test -f "$stage/extracted/Sparkle.framework/Sparkle"
    test -x "$stage/extracted/bin/generate_appcast"
    touch "$stage/extracted/.verified-$checksum"
    if [ ! -d "$destination" ]; then
        mv "$stage/extracted" "$destination"
    fi
    test -f "$destination/.verified-$checksum"
fi

case "${1:-}" in
    --framework-path) printf '%s\n' "$destination" ;;
    '') "$destination/bin/generate_keys" --account mavlo -p ||
        "$destination/bin/generate_keys" --account mavlo ;;
    *) echo "Usage: bash setup_sparkle.sh [--framework-path]" >&2; exit 2 ;;
esac
