# Mavlo

A native macOS media player for Apple Silicon built with SwiftUI, Metal (`CAMetalLayer` EDR), CoreAudio, and a patched `libmpv` (`libplacebo` + VideoToolbox).

Mavlo combines **bit-exact HDMI Dolby Atmos passthrough**, **reference HDR10 / Dolby Vision & projector tone-mapping**, **AirPods Spatial Audio**, and a **Liquid Glass library** for your local movies, TV shows, Blu-ray discs, and media servers—all in one lightweight app.

![Mavlo Home](assets/home.png)

---

## Download & Install

> **Requirements:** Apple Silicon Mac (M1 or newer). The release `.dmg` bundles `libmpv`, `ffmpeg`, `ffprobe`, and all required libraries—no Homebrew installation needed.

1. Download the latest **`Mavlo-*-AppleSilicon.dmg`** from the [Releases](../../releases) page.
2. Open the `.dmg` and drag **Mavlo** into **Applications**.
3. Launch **Mavlo** from Applications or Spotlight.

*(If you install an unsigned development build instead of a notarized release, macOS may pause the first open—go to **System Settings → Privacy & Security** and click **Open Anyway**, or run `xattr -cr /Applications/Mavlo.app`.)*

---

## Software Updates

Choose **Mavlo → Check for Updates** and optionally enable daily automatic checks. Only newer stable Apple Silicon GitHub releases with a SHA-256 digest are offered. Before opening a downloaded update, Mavlo checks the digest, the Developer ID signature of the disk image and enclosed app, the expected bundle ID and version, and macOS Gatekeeper’s notarized Developer ID assessment. Quit Mavlo and replace it in Applications using the verified disk image.

## Quick Start

1. **Add your library:** Press **⌘O** (or drag and drop folders/files onto the window) to import local movies, TV shows, or Blu-ray (`BDMV`) / DVD folders. Standard names like `Movie Title (2024).mkv` or `Show Name S02E04.mkv` match automatically.
2. **Add artwork & ratings (optional):** Press **⌘,** → **Accounts** to paste a free [TMDB read token](https://www.themoviedb.org/settings/api) for posters, title logos, cast, and episode stills (plus optional OMDb and Trakt).
3. **Press Play:** Mavlo automatically adapts to your display (MacBook XDR, OLED/HDR TV, or SDR projector) and audio hardware (HDMI Atmos soundbar/AVR, AirPods Spatial Audio, wired headphones, or USB DAC).

---

## Highlights

### Reference Video & HDR
- **True XDR & HDR Output:** Native `CAMetalLayer` EDR (`ITUR_2100_PQ` / `ITUR_2100_HLG`) with `libplacebo` Dolby Vision & HDR10 rendering, true infinite-contrast `0.0`-nit blacks, and Apple VideoToolbox hardware decoding.
- **Projector & SDR Tone-Mapping:** Automatically detects external SDR projectors (even through HDMI soundbars/AVRs) and applies `spline` HDR→SDR tone-mapping with Auto / Dark Room / Bright Room modes and 24p refresh-rate matching.
- **Cinema Polish:** Automatic constant letterbox black-bar cropping (preserving IMAX and variable-ratio titles), GPU-accelerated Ambient Glow, MetalFX upscaling, per-display `.cube` 3D LUT calibration, and a built-in SMPTE PLUGE calibration pattern.

### Dolby Atmos, Spatial Audio & Audiophile Sound
- **HDMI Bitstream Passthrough:** Bit-exact Dolby Digital+ Atmos (`192 kHz`), Dolby TrueHD MAT 2.0 Atmos (`768 kHz`), AC-3, and DTS passthrough over HDMI via CoreAudio Exclusive mode, with automatic lossless 5.1/7.1 LPCM fallback.
- **AirPods & Beats Spatial Audio:** Streams multichannel DD+ Atmos and discrete 5.1/7.1 tracks through Apple's Spatial Audio pipeline with head tracking.
- **Preferred Audio Languages:** Choose several in Settings. An available original-language track takes priority when its language is selected, followed by your preferred list.
- **Dialogue Enhancement:** Adjustable speech emphasis up to 6 dB, with center-channel balancing on supported multichannel PCM layouts. Receiver-controlled Atmos passthrough is available through the existing audio mode.
- **Headphones & DACs:** Exclusive bit-perfect USB/Thunderbolt DAC mode, 10-band per-device Graphic EQ, AutoEQ `.txt` import, wired headphone crossfeed / SOFA HRTF room virtualization, and EBU R128 loudness normalization.

### Library, Streaming & Ecosystem
- **4-Tab Liquid Glass UI:** `Home`, `Movies`, `TV`, and `Library` (with multi-category filtering by Type, Watch Status, Genre, Quality/Audio format, Decade, Rating, and Runtime), plus dedicated Movie & TV Detail pages.
- **Sources:** Local folders, Blu-ray `BDMV`/`.mpls` playlists & chapters, DVD folders/ISOs, **Plex**, **Jellyfin**, **Emby** (with remote stream quality picker), **SMB** shares, **WebDAV**, and **M3U** playlists.
- **Profiles & Sync:** Multi-viewer profiles with age maturity filters, Watch Stats, Touch ID-locked private folders, iCloud sync, and per-profile Trakt history & rating sync.
- **Library Maintenance:** Favorites and Watchlist actions in the title menu, full-file integrity checks for local and downloaded media, and connection diagnostics in source settings.
- **Smart Subtitles:** Save projector-friendly subtitle style presets and recall them for any movie.
- **Subtitle Tools:** Auto-download from OpenSubtitles, voice-envelope auto-sync (offset + FPS drift), SDH sound-cue cleaner, active speaker-tracking subtitles, dual subtitles, and offline on-device AI transcription & translation.
- **Casting & Extras:** Native macOS Picture-in-Picture, AirPlay 2, Chromecast, DLNA/UPnP, LAN Watch Party, iPhone Couch Remote (QR web remote), Skip Intro/Recap/Credits, Shazam song ID, and game controller support.

---

## Quick playback and playlists

Use **File → Open Files** to play a video, queue multiple files, or open an M3U, M3U8, or PLS playlist. **Playback → Playback Queue** offers reordering, shuffle, repeat one or the whole queue, and named playlists scoped to the current viewer. Export local queue entries as M3U8. Saved playlists refer to library titles and are included in library backups.

**Playback → Jump to Time** accepts seconds or a time such as `1:23:45`. The Playback and Tracks menus give keyboard access to chapter navigation, speed, PiP, screenshots, audio tracks, and subtitle controls. **Playback → Export Current Media** can copy compatible tracks into MKV or extract the first audio track as M4A while the movie continues playing.

The clock below the timeline shows **Credits at** when a reliable credits marker and checked bonus-scene metadata are available. The remaining-time counter still covers the complete file.

## Dolby Atmos & Home Theater Setup

Connect your Mac to an Atmos-capable soundbar or AVR over HDMI. In **Settings (⌘,) → Audio & Subs**, **Sound output: Automatic** handles routing automatically:

- When an HDMI soundbar or receiver advertising Dolby bitstream formats is connected, Mavlo locks `coreaudio_exclusive` and sends the untouched encoded stream while volume stays controlled by the receiver/soundbar.
- If a receiver only supports multichannel PCM, Mavlo outputs lossless 5.1/7.1 LPCM and preserves the speaker layout.
- Switching to AirPods or headphones automatically hands off to Spatial Audio or stereo PCM.

| Source Format | CoreAudio Carrier | Physical Format IDs |
| --- | --- | --- |
| Dolby Digital / AC-3 | 48 kHz, 2 channels | `cac3`, `iac3` |
| Dolby Digital Plus / Atmos (E-AC-3 JOC) | 192 kHz, 2 channels | `cc+3`, `cd+3`, `cec3` |
| Dolby TrueHD / Atmos (MAT 2.0) | 768 kHz, 2 channels | `mtc+`, `mtct` |

*Note: HDMI Atmos passthrough uses [CoreAudio physical stream format discovery](https://github.com/mpv-player/mpv/issues/18783) via [`hdmi.patch`](hdmi.patch). Actual Atmos decoding requires an Atmos-capable receiver/soundbar and Atmos metadata in the source file.*

### Verify Your Live Audio & Video Pipeline

To confirm your soundbar is receiving real non-mixable Atmos bitstream (or AirPods Spatial Audio) and that HDR/projector tone-mapping is active, run the included verifier while a movie is playing:

```sh
./verify_pipeline.sh           # Live hardware + playback verdict (PASS / WARN / FAIL)
./verify_pipeline.sh --watch   # Continuous live monitor
./verify_pipeline.sh --all     # Audit every movie/show in your library
```

---

Automatic HDR-to-SDR tone mapping uses the connected display and its HDR headroom. Choose **Dark Room** or **Bright Room** to match your room. For color-critical viewing, adjust Night Shift in macOS Displays settings.

## Home Theater Setup

In **Settings → Picture → Set Up Home Theater**, inspect the connected display, refresh rate, HDR headroom, and CoreAudio formats. The assistant recommends a picture mode and saves frame-rate matching, motion smoothing, blackout, native HDR, and upscaling per connected display. Select an SDR projector mode to force HDR-to-SDR BT.709, including when macOS reports a mirrored XDR screen. Other displays use their own presets or global settings. Use Global Picture Settings removes the selected display’s override. Open the calibration pattern on the display you are adjusting. Select an HDMI receiver to enable capability-based automatic audio routing. Check Playback Info and the receiver’s own Atmos indication using a known Atmos soundtrack.

## Playback Controls

These are the defaults. Change or clear playback shortcuts in **Settings → Controls**. Escape and disc navigation stay available, and holding the assigned Play or Pause key still plays at 2×.

The same tab lets you change two-finger scrolling, pinch, double-click, and swipe-to-go-back. Defaults are horizontal scrubbing, vertical volume, pinch to fill or fit, double-click for full screen, and right swipe to go back from title details.

| Shortcut | Action |
| --- | --- |
| `Space` (hold: 2×) | Play / Pause (hold for 2× speed) |
| `←` / `→` (`⇧←` / `⇧→`) | Seek ±10 s (±5 s with Shift) |
| `↑` / `↓` | Volume up / down |
| `F` / Double-Click | Toggle Full Screen |
| `P` | Toggle Picture-in-Picture |
| `B` | Toggle Ambient Glow |
| `E` | Zoom to Fill / Original Aspect |
| `W` | "What Did They Say?" (-10 s + temporary subtitles) |
| `Tab` | Skip Intro / Recap / Credits |
| `N` | Play Next Episode |
| `K` | Chapters |
| `A` / `S` / `V` | Cycle Audio / Cycle Subtitles / Toggle Subtitles |
| `Z` / `X` | Subtitle Delay ±0.1 s |
| `[` / `]` | Playback Speed |
| `,` / `.` | Frame Step Backward / Forward |
| `L` | A-B Scene Loop |
| `I` | Toggle Playback Info |
| `C` / `⇧C` | Save Tone-Mapped Screenshot / Copy On-Screen Text |
| `M` | Identify Song (Shazam) |
| `T` | Float Window on Top |
| `Esc` / `Q` | Return to Library |

---

Press **I** while watching to check the source video, decoder, display refresh rate, audio output, and dropped frames. For encoded passthrough, Mavlo shows the carrier it sends. The receiver reports the decoded format. **Copy Playback Info** copies the on-screen details without the media path.

Use **Match Metadata** from a library item’s menu to search TMDB, choose the correct result, or return to automatic matching. Choices are saved per file, so artwork refreshes keep the selected TMDB ID. For a TV show with multiple episodes, selecting a result opens a preview of all eligible episodes. Apply the match to the current episode or confirm the complete list.

## Movie Editions

Open a movie with multiple copies and use **Versions** to choose its cut, inspect the available formats and progress, or name an edition. **Prefer This Version** selects a viewer-specific default for library browsing. Continue Watching uses the most recently played unfinished edition. Each edition keeps its own local progress and watched status, even when another copy is temporarily unavailable. Trakt still receives title-level scrobbles and ratings, since its movie history does not distinguish file editions.

## Custom Collections

Choose **Add to Collections** from a title’s menu to create a collection or change membership. Open **Library → Collections** to browse, rename, or delete collections. Collections belong to the current viewer profile. Deleting a collection leaves its titles in the library.

## Smart Filters

Set any combination of Library filters, search, or sort order, then choose **Smart Filters → Manage Smart Filters → Save Current Filters**. Saved rules run against the current viewer’s library each time you select them, so titles join or leave as watch status and metadata change.

## Home Sections

The original featured title and continuous poster strip remain the default. Turn on **Settings → Library → Customize Home Sections** to show, hide, or reorder shelves for Continue Watching, Start Watching, Recently Added, collections, and smart filters. You can hide the featured title separately and restore the original Home at any time.

## Library Backup

In **Settings → Library**, export a backup or merge an existing backup into this library. It includes local folder paths, server addresses without credentials, viewer names and limits, playback settings, pinned TMDB matches, movie edition names and preferences, and local watch history. Restore imports newer history and keeps existing server sign-ins and pinned matches. Use **Edit** beside a restored server to sign in again, and reselect folders that require permission.

## Cloud Storage

Add your cloud provider’s Finder folder as a regular library folder. Use the provider’s offline setting to keep the files on this Mac. WebDAV can browse a supported remote folder and download media for offline playback, including matching text sidecars. Discovery is one level deep. See the [cloud storage evaluation](CLOUD_STORAGE.md) for provider setup and test coverage.

## Offline Downloads

Choose **Download for Offline** in a Plex, Jellyfin, Emby, or WebDAV title’s menu. Open **Library → Downloads** to pause, retry, remove, or play a completed copy. Downloads use the original direct-play file and include its embedded tracks. Completed copies and partial transfers survive a relaunch. Resume reauthorizes against the configured server and continues the saved byte range when the server supplies a valid media validator. If the server cannot safely resume the range, the download restarts. Request URLs, tokens, and headers are kept out of the download index and transfer checkpoints.

Use **Library → Downloads → Storage Limit** to cap media, partial files, and downloaded subtitles. Lowering the limit keeps existing files and blocks new writes when the limit is reached. The captions button on a completed download saves available server-provided SRT, ASS, SSA, and WebVTT sidecars. They appear in the subtitle picker during offline playback.

Mavlo queues the primary viewer’s server progress, watched marks, and resets across relaunches. After reconnecting, a newer dated server update wins. If the server supplies no comparable timestamp, the queued local change wins. Pending writes are scoped to the configured source and sign-in. Reconnect with the original credentials to replay them. For an Emby or Jellyfin API key without a user identity, enter the server’s **Watch Sync User ID** in the source settings. Trakt and iCloud remain separate integrations.

When a supported stream is interrupted, Mavlo retries the connection and can reopen the stream near the last playback position. **Retry Sources** in Library refreshes unavailable servers. Mavlo keeps the last successful Plex, Jellyfin, Emby, and WebDAV listings on disk without stream URLs or credentials, so remote titles and cached artwork remain browsable after relaunch. Offline titles are marked in the library, and downloaded copies remain playable. Reconnecting refreshes the catalogue while preserving title identity and progress.

**Server stream:** Open Stream Info or the Stream Quality menu during playback. Mavlo displays Direct Play, Direct Stream, or Transcode when the server reports a decision for this device and item. Until it can confirm the decision, it shows which delivery mode was requested. Downloaded copies are identified separately.

## Accessibility

During playback, open **More Playback Controls → Customize Playback Controls** or use **Settings → Controls**. Drag controls between rows and reorder them in place. Drag a control back to **Available Controls** to remove it, or use each control’s menu with the keyboard. Play/Pause stays centered, with room for four controls on either side and five in the top row. The camera saves a screenshot. Clip export, A–B loop, bookmarks, and the iPhone remote have their own controls.

The library and playback controls expose labels, selection and watch progress to VoiceOver. Sliders and the playback timeline support accessible adjustment and keyboard focus. Enable **Settings → Controls → Keep Playback Controls Visible** if you prefer the HUD to stay onscreen. Mavlo respects macOS Reduce Motion, Increase Contrast and Reduce Transparency preferences in the library and main playback controls.

## Share a Movie From Your Mac

### Direct SharePlay over the internet

On the host Mac, open a local movie and choose **Playback → Share Original via SharePlay**. Guests who have Mavlo installed join from the normal SharePlay invitation. The app attempts a direct encrypted peer connection and opens the same original movie on the guest Mac. The guest follows the host's playback and can select the original embedded audio and subtitle tracks.

This mode uses [free STUN discovery](https://developers.cloudflare.com/realtime/turn/faq/) and has no relay fallback. Some NAT and firewall combinations prevent a direct connection. The host's upload speed must sustain the original bitrate. Closing the host movie or choosing **Stop Sharing Original Movie** ends the session.

Run `bash Tests/run-direct-movie-share-fixture.sh` for a two-process WebRTC playback check through libmpv. Add `--loopback-test` to test without the internet discovery service. A FaceTime join with two Apple Accounts is a separate device check.

### Local address sharing

1. Open a local movie and choose **Playback → Share on Local Network**. Select the network, start sharing, and copy the invite.
2. On the other Mac, open the invite in Mavlo or paste it into **File → Join Shared Movie**. The guest follows the host’s play, pause, seek, and speed changes.
3. Stop sharing in the same panel or close the movie to revoke the invite.

Both Macs need Mavlo. The movie streams straight from the host as its original file, with its embedded audio and subtitles. Playback quality depends on the host’s upload speed and the guest’s connection. Share Movie uses plain HTTP on the local network. For another home, connect the Macs through a private VPN such as Tailscale, give the guest access to the host Mac, and choose the VPN address in the share panel. [Tailscale device sharing](https://tailscale.com/docs/features/sharing)

Run `bash Tests/run-movie-stream-fixture.sh` on a Mac with a private IPv4 address. The fixture verifies original bytes, playback-state updates, range seeks, invitation scope and revocation, plus decoding and seeking through Mavlo’s libmpv build. A second Mac is needed to verify live Wi-Fi and VPN sessions.

## Optional Services

Configure any of these in **Mavlo → Settings (⌘,) → Accounts**:

- **[TMDB](https://www.themoviedb.org/settings/api):** Supplies posters, backdrops, title logos, cast, trailers, and episode metadata using a free API Read Access Token. *This product uses the TMDB API but is not endorsed or certified by TMDB.*
- **[OMDb](https://www.omdbapi.com/apikey.aspx):** Adds Rotten Tomatoes and Metacritic scores alongside IMDb and TMDB ratings.
- **[Trakt](https://trakt.tv/oauth/applications):** Two-way watch history, scrobbling, watchlist, and personal ratings via OAuth PKCE. Copy the Redirect URI shown in **Settings → Accounts → Trakt** into your Trakt app and enter your Client ID.

API keys and OAuth tokens are stored in your **macOS Keychain**. Local caches, thumbnails, and `playback.log` are stored in `~/Library/Caches/Mavlo`.

---

## Build From Source (Developers)

Tested on Apple Silicon with Xcode and [Homebrew](https://brew.sh/).

```sh
git clone https://github.com/KelvinMathew2004/Mavlo.git
cd Mavlo
brew install mpv ffmpeg meson ninja pkgconf luajit go
bash build.sh
open Mavlo.app
```

`build.sh` clones a [pinned mpv revision](https://github.com/mpv-player/mpv/tree/412645e6e2cec228d6f3360e0e88f1f6bcdeddb1), applies [`hdmi.patch`](hdmi.patch), and compiles `libmpv.2.dylib`.

- **Local unsigned build:** `MAVLO_SIGNING_IDENTITY="-" bash build.sh`
- **Build standalone `.dmg` (Developer ID + optional Notarization):**

```sh
# One-time Apple Notary Service keychain setup:
xcrun notarytool store-credentials "mavlo-notary" \
  --apple-id "YOUR_APPLE_ID" --team-id "YOUR_TEAM_ID" --password "APP_SPECIFIC_PASSWORD"

# Build, bundle all dylibs + ffmpeg/ffprobe, sign, notarize, and staple:
MAVLO_NOTARY_PROFILE=mavlo-notary ./release_dmg.sh 1.0.0
```

---

## Mac Continuity

For the primary viewer, iCloud Sync shares watch state, ratings, and playback delays using stable matched-title identities across Macs. Independent editions with distinct names retain their own progress; unnamed independent versions and unmatched files fall back to file identity. Concurrent edits appear in **Settings → Accounts → iCloud Sync**, where you can choose the state to keep. The local journal preserves offline edits for the next sync.

The couch remote displays its connection status on the Mac and phone. Scan the pairing QR code or copy the link from playback settings. Remote controls disable while the phone is disconnected.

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

### Audio sync calibration

Choose **Help → Play Audio Sync Test**. Open the player’s audio controls and adjust **Audio Sync** until the quiet tone aligns with the square flashing. Save the delay for the current output when it lines up. The clip loops through Mavlo’s regular playback pipeline and uses stereo PCM. Confirm the result with a real Atmos track if the receiver reports a different delay for encoded audio.

### Trakt watch tracking

Mavlo sends a completed viewing at a named credits chapter, a detected credits segment, or natural playback end. Pausing or leaving a title early saves progress. **Settings → Accounts → Trakt** shows when Trakt confirms a viewing. Completed viewings are queued on disk and sync automatically when connected, including after relaunch or reconnecting. History refreshes in the background.

### Playback diagnostics and dependencies

Choose **Help → Export Playback Diagnostics…** to save a JSON report of the current playback session and the most recent playback failure. The report includes selected technical measurements and categorized log signals. The export omits movie titles, paths, server addresses, device identities, credentials, and raw log messages. **Help → Export Redacted Crash Summary…** creates a separate local JSON summary from a Mavlo macOS .ips report you select. Review the saved file before sharing it.

Validate a signed, mounted app before publishing. The verifier checks the dependency closure and runs the bundled helpers after relocating the app.

```sh
python3 tools/verify_release_bundle.py "/Volumes/Mavlo/Mavlo.app"
```

The standalone DMG build generates `Contents/Resources/DependencyNotices/manifest.json` inside Mavlo.app. It records the bundled libraries and helpers, installed version or commit, original binary SHA-256, upstream source links, available installed license notices, and the mpv HDMI patch. Packages marked `review_required` need additional notice review before distribution. The current local helper build enables GPL components and version 3 licensing. The release review tracks the project license, corresponding sources and build inputs, and permissions for bundled assets. [FFmpeg licensing guidance](https://ffmpeg.org/legal.html)

### Companion prototype

[The Mavlo Companion prototype](Companion/README.md) builds for Apple TV, iPad, and iPhone using SwiftUI and AVKit. The prototype opens direct HTTPS media and HLS streams and resumes finite videos on the device. The Mac library and HDMI features continue to use their existing native implementation. The [provider extension evaluation](Companion/PROVIDER_EXTENSIONS.md) records contracts for future subtitle and metadata integrations.

## Credits

Powered by [mpv](https://github.com/mpv-player/mpv), [FFmpeg](https://ffmpeg.org/), [libass](https://github.com/libass/libass), and [libplacebo](https://code.videolan.org/videolan/libplacebo), rendered natively through Apple's Metal, CoreAudio, VideoToolbox, AVKit, and Vision frameworks. Provider trademarks and logos belong to their respective owners.