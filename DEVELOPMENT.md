# Mavlo development

Build, test, and package Mavlo on an Apple Silicon Mac. For installation and playback, see the [user guide](GUIDE.md).

## Build from source

Tested on Apple Silicon with Xcode and [Homebrew](https://brew.sh/).

```sh
git clone https://github.com/KelvinMathew2004/Mavlo.git
cd Mavlo
brew install mpv ffmpeg meson ninja pkgconf go
bash build.sh
open Mavlo.app
```

`build.sh` clones a [pinned mpv revision](https://github.com/mpv-player/mpv/tree/412645e6e2cec228d6f3360e0e88f1f6bcdeddb1), applies [`hdmi.patch`](hdmi.patch) and [`scene-crop.patch`](scene-crop.patch), and compiles `libmpv.2.dylib`. The project’s `Mavlo.app` link points to a per-checkout build in `~/Library/Developer/Mavlo` so File Provider metadata cannot invalidate the bundle signature. The build verifies and statically links Lua 5.2.4 for mpv scripts. Keep LuaJIT out of the hardened app because its generated code can trigger a code-signing termination during playback startup.

- **Local unsigned build:** `MAVLO_SIGNING_IDENTITY="-" bash build.sh`
- **Build standalone `.dmg` (Developer ID + required notarization):**

```sh
# One-time Apple Notary Service keychain setup:
xcrun notarytool store-credentials "mavlo-notary" \
  --apple-id "YOUR_APPLE_ID" --team-id "YOUR_TEAM_ID" --password "APP_SPECIFIC_PASSWORD"

# Build, bundle all dylibs + ffmpeg/ffprobe, sign, notarize, and staple:
MAVLO_NOTARY_PROFILE=mavlo-notary ./release_dmg.sh 1.0.0
```

---

Signed releases are staged until signature, relocation, notarization, stapling and Gatekeeper checks pass. Use `MAVLO_RELEASE_IDENTITY=- bash release_dmg.sh 1.2.1` only for a local test image.

## Regression checks

Install FFmpeg, then run the letterbox checks from the repository root.

```sh
mkdir -p .build
swiftc Letterbox.swift Tests/LetterboxTests.swift -o .build/LetterboxTests
.build/LetterboxTests
swiftc PlaybackDiagnostics.swift Tests/PlaybackDiagnosticsTests.swift -o .build/PlaybackDiagnosticsTests
.build/PlaybackDiagnosticsTests
bash Tests/run-media-quality-checks.sh
swiftc MovieEditions.swift SubtitlePresets.swift LibraryBackup.swift Tests/LibraryBackupTests.swift -o .build/LibraryBackupTests
.build/LibraryBackupTests
swiftc MovieEditions.swift SubtitlePresets.swift LibraryBackup.swift Tests/MovieEditionsTests.swift -o .build/MovieEditionsTests
.build/MovieEditionsTests
bash Tests/run-offline-checks.sh
swiftc CloudContinuity.swift Tests/CloudContinuityTests.swift -o .build/CloudContinuityTests
.build/CloudContinuityTests
swiftc CouchRemoteProtocol.swift Tests/CouchRemoteProtocolTests.swift -o .build/CouchRemoteProtocolTests
.build/CouchRemoteProtocolTests
swiftc ServerWatchQueue.swift Tests/ServerWatchQueueTests.swift -o .build/ServerWatchQueueTests
.build/ServerWatchQueueTests
swiftc ServerCatalogue.swift Tests/ServerCatalogueTests.swift -o .build/ServerCatalogueTests
.build/ServerCatalogueTests
swiftc ServerPlaybackDecision.swift Tests/ServerPlaybackDecisionTests.swift -o .build/ServerPlaybackDecisionTests
.build/ServerPlaybackDecisionTests
swiftc PlaybackShortcuts.swift Tests/PlaybackShortcutsTests.swift -o .build/PlaybackShortcutsTests
.build/PlaybackShortcutsTests
swiftc PlaybackGestures.swift Tests/PlaybackGesturesTests.swift -o .build/PlaybackGesturesTests
.build/PlaybackGesturesTests
swiftc MovieEditions.swift LibraryCollections.swift SubtitlePresets.swift LibraryBackup.swift Tests/LibraryCollectionsTests.swift -o .build/LibraryCollectionsTests
.build/LibraryCollectionsTests
swiftc MovieEditions.swift SmartLibraryFilters.swift LibraryCollections.swift SubtitlePresets.swift LibraryBackup.swift Tests/SmartLibraryFiltersTests.swift -o .build/SmartLibraryFiltersTests
.build/SmartLibraryFiltersTests
swiftc MovieEditions.swift HomeLayout.swift SubtitlePresets.swift LibraryBackup.swift Tests/HomeLayoutTests.swift -o .build/HomeLayoutTests
.build/HomeLayoutTests
swiftc TheaterSetup.swift Tests/TheaterSetupTests.swift -o .build/TheaterSetupTests
.build/TheaterSetupTests
swiftc TheaterSetup.swift CinemaPresets.swift Tests/CinemaPresetsTests.swift -o .build/CinemaPresetsTests
.build/CinemaPresetsTests
swiftc AccessibilityValues.swift Tests/AccessibilityValuesTests.swift -o .build/AccessibilityValuesTests
.build/AccessibilityValuesTests
swiftc ReleaseUpdateManifest.swift SignedReleaseVerifier.swift Tests/ReleaseUpdateTests.swift -o .build/ReleaseUpdateTests
.build/ReleaseUpdateTests
```

### Server compatibility

After building Mavlo with `build.sh`, run `bash Tests/run-server-compatibility.sh`. The runner uses the existing libmpv build and starts a local fixture, so it needs no server credentials. Set `MAVLO_MPV_DIR` if libmpv was built outside `.build/mpv`.

The suite compiles the production clients and checks each server’s authenticated catalogue, expired and refreshed credentials, watch-state timestamps and writes, external subtitles, original media bytes, and download progress. It covers distinct library, media-source, part, and subtitle IDs, including multiple renditions. The fixtures validate request and response handling. They do not replace testing against live server versions.

### Playback fixtures

Run `bash Tests/run-mac-playback-checks.sh` for the Mac playback, media quality, accessibility, audio sync, and theater preset checks. Pass a Dolby Vision fixture directory to include the embedded renderer.

Run `bash Tests/run-playback-fixtures.sh` after building libmpv. The suite generates short synthetic SDR, anamorphic, HDR10, and HLG clips and embedded/external subtitles with FFmpeg. It checks pause, seek, resume, track selection, aspect ratio changes, color metadata, and decoded 5.1 and 7.1 PCM using Mavlo’s patched libmpv with headless audio and video output. Receiver-level Atmos passthrough requires a separate HDMI test. To test your own Dolby Vision sources, pass three fixture files in profile 5, 7, and 8 order to the same script. The optional checks validate the track profile and decoder parameters. For the published FATE clips and the app’s graphical SDR-target test, see [Dolby Vision fixtures](Tests/DolbyVisionFixtures.md).

Run `bash Tests/run-pip-fixture.sh` in a logged-in macOS graphical session for the native PiP regression. It opens an independent synthetic-video window, checks entry and return three times with the production player and PiP controller, and checks that programmatic exit does not pause playback. The test prints the route and display backing scale.

### Movie sharing fixtures

Run `bash Tests/run-direct-movie-share-fixture.sh` for a two-process WebRTC playback check through libmpv. Add `--loopback-test` to test without the internet discovery service. A FaceTime join with two Apple Accounts is a separate device check.

Run `bash Tests/run-movie-stream-fixture.sh` on a Mac with a private IPv4 address. The fixture verifies original bytes, playback-state updates, range seeks, invitation scope and revocation, plus decoding and seeking through Mavlo’s libmpv build. A second Mac is needed to verify live Wi-Fi and VPN sessions.

### Cloud storage fixtures

Run `bash Tests/run-server-compatibility.sh` after building libmpv. The cloud cases scan a locally materialized directory through the production library scanner, then use the production WebDAV client against a loopback server to test authenticated listing, rejected credentials, account isolation, persistent catalogue entries, matching sidecar subtitles, a byte range, and pause/relaunch/resume with a rotated app password. The production download engine verifies the resulting original bytes. The media bytes are synthetic fixtures. No commercial provider accounts, Finder placeholder hydration, or video decoding were exercised.

The direct adapter fixtures check pagination, stable media IDs, account mismatch rejection, matching sidecars, and the provider-specific original download request. Browser sign-in, automatic token renewal, and live accounts remain release checks.

## Release verification

Validate a signed, mounted app before publishing. The verifier checks the dependency closure and runs the bundled helpers after relocating the app.

```sh
python3 tools/verify_release_bundle.py "/Volumes/Mavlo/Mavlo.app"
```

The standalone DMG build generates `Contents/Resources/DependencyNotices/manifest.json` inside Mavlo.app. It records the bundled libraries and helpers, installed version or commit, original binary SHA-256, upstream source links, available installed license notices, and the mpv HDMI patch. Packages marked `review_required` need additional notice review before distribution. The current local helper build enables GPL components and version 3 licensing. The release review tracks the project license, corresponding sources and build inputs, and permissions for bundled assets. [FFmpeg licensing guidance](https://ffmpeg.org/legal.html)

### Sparkle releases

Mavlo uses Sparkle 2.11.1 for update-enabled builds. The public EdDSA key is in `sparkle-public-key.txt`. Run `bash setup_sparkle.sh` on the publishing Mac to initialize or locate the `mavlo` Keychain entry. On another Mac, import the existing release key through Sparkle's `generate_keys` before publishing. Keep any private-key backup outside the checkout.

Prepare a notarized installer, notarized Sparkle ZIP, and signed appcast locally:

```sh
MAVLO_NOTARY_PROFILE=mavlo-notary bash release.sh 1.4.1 141 "Release notes"
```

Use a build number higher than the last one published. To publish, supply `dist/Mavlo-<version>-Source.tar.gz` with the corresponding source and build inputs, including a `./Mavlo-<version>.tar.gz` git archive of the commit being released. Run the command above with `--publish` before the version on a clean `main` with GitHub CLI access. It verifies the draft uploads, publishes the release, and then pushes the signed `appcast.xml` to `main`. Older Mavlo installs use the Apple Silicon DMG on the same release to move to the first Sparkle-enabled version.

Full Sparkle ZIPs from published builds stay in `.releases/history/` for delta generation. Keep recent archives there or copy them from GitHub Releases when moving to another Mac. The first Sparkle release needs only a full archive. Later releases include up to three deltas when Sparkle finds compatible bases and the patches are smaller. GitHub's raw endpoint serves the appcast. GitHub Releases serves the ZIP and deltas.

## Companion development

The [Companion development prototype](Companion/README.md) contains an experimental SwiftUI and AVKit player for Apple TV, iPad, and iPhone.
