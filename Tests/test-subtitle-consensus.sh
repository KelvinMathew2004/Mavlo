#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
dir=$(mktemp -d)
trap 'unlink "$dir/check.swift"; rmdir "$dir"' EXIT
sed -n '/^struct SubtitleSyncResult:/,/^\/\/\/ Aligns text subtitle/p' Playback.swift >"$dir/check.swift"
cat >>"$dir/check.swift" <<'SWIFT'
let fit = SubtitleSyncResult.consensus
precondition(fit([(10,57.8)]) == nil)
precondition(fit([(90,0.1),(300,-0.1),(600,57.8)])?.delay == 0)
precondition(fit([(100,4),(400,4),(800,4)])?.delay == 4)
precondition(fit([(100,2),(400,9),(800,-7)]) == nil)
precondition(fit([(100,5),(400,17),(800,33)])?.speed == 25.0/24)
precondition(fit([(100,57.8),(400,57.7)]) == nil)
for sign in [-1.0, 1.0] {
    let result = fit([(100,sign * 1.4),(500,sign * 1.8)])
    precondition(result?.delay == sign * 1.6)
}
print("Subtitle timing regression checks passed")
SWIFT
swift "$dir/check.swift"
