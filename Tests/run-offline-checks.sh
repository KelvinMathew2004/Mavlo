#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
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
swiftc -enable-bare-slash-regex OfflineTransfer.swift OfflineStorageBudget.swift OfflineSubtitles.swift ServerWatchQueue.swift OfflineDownloads.swift ServerReconnect.swift Tests/OfflineDownloadsTests.swift -o "$tmp/checks"
swiftc OfflineSubtitles.swift ServerPlaybackDecision.swift ServerWatchQueue.swift ServerWatchSync.swift Tests/ServerWatchServiceTests.swift -o "$tmp/watch"
python3 Tests/OfflineFixture.py "$tmp/endpoint" &
fixture_pid=$!
for attempt in {1..100}; do
    if [ -s "$tmp/endpoint" ]; then break; fi
    sleep 0.05
done
"$tmp/checks" "$(cat "$tmp/endpoint")"

"$tmp/watch" "$(cat "$tmp/endpoint")"
