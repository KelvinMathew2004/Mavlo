# Mavlo Mac player audit

December 19, 2026. Reviewed the native macOS build, its playback and library entry points, the automated fixtures, and the published capabilities of IINA, VLC, QuickTime Player, and Infuse. The target is everyday Mac playback and home theater, including use without a managed library.

## Everyday playback

| Workflow | Mavlo today | Remaining gap |
| --- | --- | --- |
| Open local files, discs, streams and queues | A native Open Files command, Finder and drag-and-drop entry points, direct network URLs, Blu-ray and DVD navigation, multi-file queues, and M3U/M3U8/PLS import | More streaming protocol and playlist dialect fixtures would make compatibility claims easier to verify. [VLC Mac player documentation](https://docs.videolan.me/vlc-user/desktop/3.0/en/gettingstarted/desktopoverview/mac/index.html) |
| Navigate and control video | Playback and Tracks menus, jump to a time, chapter and frame stepping, speed and A–B controls, per-device audio sync, track switching, screenshots, and gestures | The HUD supports saved drag-and-drop layouts with a fixed center transport and capped rows. Menu, queue, and HUD editing still need a hands-on VoiceOver pass. [IINA](https://iina.io/) [QuickTime Player](https://support.apple.com/guide/quicktime-player/open-and-play-a-file-qtp6cee0761b/mac) |
| Organize and reuse playback order | Ordered per-viewer playlists, reorder, shuffle, repeat one, repeat queue, local M3U8 export, and library backup. The central playback gate also applies to imported playlists. | Named playlists currently resolve saved references from the library. Ad-hoc files and links can stay in the session queue. Guest playlists are session-only. [Infuse](https://firecore.com/infuse) |
| Export media | A–B or short clips, subtitle burn-in for the supported clip path, background MKV remux, and M4A audio extraction. Failed full-file output preserves the destination. | Full-resolution H.264/HEVC export presets, batch conversion, and VLC-style stream output are outside the current exporter. [QuickTime Player export](https://support.apple.com/guide/quicktime-player/export-movies-qtp20e395859/mac) [VLC Mac player documentation](https://docs.videolan.me/vlc-user/desktop/3.0/en/gettingstarted/desktopoverview/mac/index.html) |
| Resume, sync, and watch remotely | Local resume, Trakt completion and removal reconciliation, server state queues, iCloud conflict handling, remote libraries, offline downloads, and cloud folder adapters | Trakt needs a live two-way smoke test. Direct cloud browsing is download-first with manually supplied tokens. Browser sign-in, refresh, online cloud playback, and real-provider validation remain open. [Infuse](https://firecore.com/infuse) |
| Extend the player | Custom keyboard shortcuts, gestures, EQ, and rendering controls | IINA’s third-party plugin ecosystem is a remaining gap. Mavlo has no equivalent plugin host. [IINA](https://iina.io/) |

## Subtitle quality checklist

| Area | Handling | Verification and limits |
| --- | --- | --- |
| Language and selection | Match the preferred language across common tag aliases. Keep provider language names in the picker and show a readable fallback for untagged tracks. | Fixtures verify English and Malayalam labels, regional aliases, track metadata, and automatic selection. |
| Character encoding | Repair known punctuation corruption such as `Iâ€™ll` and `Youâ€¦`. Use catalogue metadata when available, and keep uncertain legacy bytes available to libmpv’s charset handling. | Tested Windows-1252 and Latin-1-style UTF-8 corruption, BOMs, ASS tokens, and valid multilingual text. One cached real-world file was checked against its original cue timestamps. Ambiguous encodings and already-lost characters still need manual intervention or another source. |
| Cue timing and readability | Preserve cue timing and line breaks during punctuation repair. Offer per-track offsets, sync adjustment, text size, contrast backdrop, position, and saved styles. | Automated tests cover cue text and timestamp preservation. Long-line wrapping, projected viewing distance, and bidirectional layout need visual verification. |
| Authored and image tracks | Use libass for complex ASS/SSA and the video renderer for image subtitles. Recognizable text corruption can be repaired in a cached external copy. | Tests preserve ASS control sequences and leave PGS/SUP bitmap data untouched. Visually validate karaoke, positioned signs, Ruby, right-to-left scripts, and DVD/PGS palette handling on representative media. |
| Reuse across output modes | Subtitle selection, dual subtitles, forced-only handling, native text overlays, PiP, and supported casting paths exist. | Rendering and track parity across PiP, AirPlay, Chromecast, DLNA, and external receivers still need a hardware matrix. [Infuse subtitle documentation](https://support.firecore.com/hc/en-us/articles/215090967-Using-Subtitles) |

The wall-clock estimate now shows **Credits at** during the main feature when there is a valid credits marker and the movie metadata has been checked for bonus scenes. Named mid- or post-credits chapters override that estimate. Unknown metadata or a missing marker leaves the full-runtime estimate in place. This is a metadata and chapter check, with no claim of frame-level scene detection.

## Theater and release confidence

- **Passed here:** generated SDR/HDR10/HLG playback, seek and pause, separate and embedded subtitles, changing aspect ratio, and headless Dolby Vision Profile 5/7/8 checks against checksum-verified FFmpeg FATE samples. Surround fixtures check 48 kHz AC-3, E-AC-3, TrueHD and DTS decoding to 5.1 PCM, and FLAC decoding to 7.1 PCM. Media quality fixtures cover HUD layout and persistence, playlist ordering, the clock policy, export cancellation and destination preservation, library state, downloads, and subtitle repairs.
- **Server fixtures:** Plex, Jellyfin, Emby, account isolation, watch state, protected media gates, and authenticated WebDAV. Direct cloud adapter fixtures exercise pagination, requested media bytes, and account mismatch handling. Provider OAuth and actual service behavior remain release checks.
- **Prior Mac evidence:** three 2× Retina native PiP entry and restoration cycles and visual window coverage. The fresh background run leaves the user's playback in place. Automatic PiP behavior, non-Retina sizing, and hands-on menu verification remain device checks.
- **Physical validation outstanding:** Epson HDMI refresh and tone mapping, DD+ and TrueHD Atmos receiver indication, DTS-HD, AirPods, measured Dolby Vision colors and Profile 7 enhancement behavior, display sleep, HDMI reconnect, and sustained 4K playback on the target hardware. SharePlay, second-Mac continuity, physical couch remote, and Apple TV controls need their intended accounts and devices.
- **Distribution:** keep the public release gated on the clean-Mac install, signed and notarized final artifact, repository license decision, corresponding sources and build inputs, and an asset-license review. A relocated local bundle passing linkage checks is separate from the clean-Mac install.

## Engineering follow-through

1. Run the consolidated Mac playback suite before release. Extend the release job with subtitle composition, hands-on keyboard and VoiceOver, and live provider smoke tests.
2. Register the cloud applications and implement authorized browser sign-in and refresh. Validate online streaming and offline range resume on actual accounts.
3. Reduce the remaining Swift concurrency and AVFoundation deprecation warnings through small playback-preserving changes. Keep Dolby signaling, PiP, and display-switch regression checks separate from refactors.
4. Finish the cross-device and distribution checks in the [roadmap](ROADMAP.md).
