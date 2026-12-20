# Mavlo roadmap

Prioritize dependable Mac playback, projector and receiver setups, and fast library maintenance. Hardware-dependent claims move to the README once verified on the relevant equipment.

## Competitor benchmarks

| Player | Useful benchmark | Mavlo priority |
| --- | --- | --- |
| [Infuse](https://firecore.com/infuse) | Unified library, iCloud continuity, cloud sources, and Apple TV and mobile clients | Make Mac library corrections and recovery dependable. Expand to other Apple devices after validating the Mac pipeline. |
| [IINA](https://www.iina.io/) | Customizable Mac controls, shortcuts, native interactions, and extensions | Add shortcut and gesture editing before opening a plugin API. Keep the default controls simple. |
| [Plex](https://support.plex.tv/articles/multiple-editions/) | Distinct editions and playback versions, plus [offline downloads](https://support.plex.tv/articles/downloads-overview/) | Improve the existing Versions picker, then add durable downloads for supported server sources. |
| [Jellyfin](https://jellyfin.org/docs/general/clients/index.html) | Direct play, remuxing, and transcoding based on client support | Explain why a stream transcodes and make network recovery predictable. |

## P0 · Release and playback confidence

- [ ] Test auto and manual PiP resize, return, and close on Retina and non-Retina screens.
- [ ] Verify DD+ Atmos and TrueHD Atmos on a receiver. Record the source metadata, transport, and receiver indication separately.
- [ ] Test the Epson playback path with SDR and HDR sources, 23.976/24 fps, display sleep, HDMI reconnect, and dark- and bright-room tone mapping.
- [x] Test generated SDR, HDR10, and HLG source fixtures with the patched libmpv.
- [x] Validate Dolby Vision profiles 5, 7, 8.1, and 8.4 with FFmpeg FATE fixtures and Mavlo’s embedded renderer using an SDR target.
- [ ] Verify Dolby Vision output color against a reference display and confirm Profile 7 enhancement-layer behavior.
- [x] Add an automated libmpv fixture suite for seek, pause, resume, subtitles, and changing aspect ratio.
- [x] Automate repeated PiP entry and return with a graphical playback session. Verified three native AVKit cycles on the Mac’s 2× display, including immediate closure and re-entry.
- [x] Verify the local Developer ID candidate through notarization, stapling, Gatekeeper, and SharePlay entitlement inspection.
- [x] Verify bundled linkage and a relocated FFmpeg/FFprobe smoke test with a system-only PATH.
- [ ] Test a clean install on a Mac without Homebrew and publish the final DMG after the audit is complete.
- [ ] Verify SharePlay start, late join, resync, and missing titles on two Apple Accounts.
- [x] Verify live Shazam catalog matching through Mavlo’s production song-identification code in a Developer ID test bundle.
- [x] Generate an inventory of bundled dependency versions, installed license notices, and source links during DMG packaging.
- [ ] Review source-distribution obligations for the shipped GPL-enabled FFmpeg and the exact libmpv build. The signed candidate has notices for all 38 dependency packages.
- [x] Add user-initiated playback diagnostics and a local, redacted macOS crash summary export.

## P1 · Library and theater usability

- [x] Expand Stream Info into a panel with separate source, rendering, display, output, and dropped-frame details.
- [x] Add a TMDB search and manual match picker with a way to restore automatic matching.
- [x] Show resolution, HDR mode, audio format, and file size for inspected local files in the existing Versions picker.
- [x] Let users name distinct cuts, choose a preferred version, and keep progress separate for different edits of a movie.
- [x] Add preview and confirmation for applying a corrected TV match to an entire show.
- [x] Add library backup and restore for source locations, playback settings, pinned matches, and local watch state. Keep credentials out of backups and let users reconnect restored sources.
- [x] Add custom collections per viewer.
- [x] Add Favorites and Watchlist actions using viewer collections.
- [x] Add reusable named subtitle style presets, including library backup.
- [x] Add adjustable dialogue enhancement that preserves supported multichannel layouts.
- [x] Add on-demand full-file audio and video decoding integrity checks for local and downloaded media.
- [x] Add native playback and track menus, absolute time entry, and multi-file opening.
- [x] Add ordered playlists, queue controls, and local M3U/PLS interoperability.
- [x] Add background MKV remux and M4A audio export.
- [x] Normalize recognized subtitle punctuation damage in downloaded and external text, and show provider language names.
- [x] Show a credits-aware wall-clock estimate for movies with checked bonus-scene metadata.
- [x] Save and reapply live Library filters per viewer.
- [x] Add optional Home shelves with viewer-specific order, visibility, and a reset to the original layout.
- [x] Offer the theater assistant during first launch for new libraries and keep it available in Settings.
- [x] Add a looping flash-and-tone audio sync test with per-output delay saving.
- [x] Save per-display cinema presets for SDR projection, OLED, and laptop playback.
- [x] Add playback shortcut editing with conflict detection and a reset action.
- [x] Add customizable playback gestures with a reset action.
- [x] Add drag-and-drop playback controls with independent capture and viewing actions, centered transport, and capped rows.
- [x] Test 48 kHz AC-3, E-AC-3, TrueHD, DTS, and FLAC decoding to multichannel PCM in the embedded libmpv build.
- [x] Improve keyboard focus, accessible labels and adjustable playback controls, with reduced-motion and increased-contrast options.
- [ ] Perform a full hands-on VoiceOver and projector viewing-distance audit.
- [x] Add opt-in automatic GitHub checks, verified Developer ID disk image downloads, and a user-approved installation path.

## P2 · Media server and offline reliability

- [x] Add a source connection and catalogue diagnostic with credential-expiry and network failure feedback.
- [x] Show Direct Play, Direct Stream, or Transcode when the server reports its decision.
- [x] Retry interrupted Plex, Jellyfin, and Emby playback at the last position and expose a manual source refresh.
- [x] Download original Plex, Jellyfin, and Emby media with embedded tracks, in-session pause and retry, and removal controls.
- [x] Persist partial downloads across relaunches and resume with freshly authorized byte-range requests.
- [x] Add optional storage limits and sidecar subtitle downloads.
- [x] Queue server watch-state updates while offline. Reconcile server timestamps and isolate queues by server sign-in.
- [x] Add a loopback compatibility suite for Plex, Jellyfin, and Emby covering authentication, token expiry, watch state, subtitles, download estimates, and distinct source IDs.
- [x] Keep the last successful server listing visible when a running session loses its connection.
- [x] Persist a credential-free server catalogue for offline browsing across relaunches.
- [x] [Evaluate cloud storage sources](CLOUD_STORAGE.md) for the local library, WebDAV, and offline transfer engine.
- [x] Prototype WebDAV offline downloads, a persistent catalogue, and matching text sidecars.
- [ ] Verify WebDAV listing, range/resume, and subtitles against live cloud provider accounts.

## P3 · Companion experiences

- [x] Improve continuity across Macs, including stable watch-progress identities and explicit conflict resolution.
- [ ] Verify iCloud continuity with two signed-in Macs and simultaneous offline edits.
- [x] Refine the existing couch remote with clearer session status and accessible controls.
- [ ] Verify couch remote controls and accessibility on a physical iPhone.
- [x] Stream a selected movie directly from one Mac to another with a revocable invite and host-led playback.
- [x] Use SharePlay invitations to negotiate a direct internet stream with free STUN discovery and no relay fallback.
- [ ] Verify a native FaceTime join and playback with two Apple Accounts on separate networks. Evaluate an optional bandwidth-limited stream.
- [x] [Prototype a native Apple TV companion and evaluate the shared iPad and iPhone app](Companion/README.md).
- [ ] Verify the Apple TV companion on tvOS hardware and expand the shared catalogue and media capabilities.
- [x] [Evaluate extension boundaries for subtitle and metadata providers](Companion/PROVIDER_EXTENSIONS.md).

## Public release gate

The original audit also requires follow-through beyond the current Mac milestone.

- [ ] Confirm the project’s distribution license and the corresponding source and build information for bundled dependencies and shaders.
- [x] Integrate direct Google Drive, Dropbox, and OneDrive folder catalogues and offline transfers using provider-issued access tokens.
- [ ] Register provider applications, add browser sign-in and token renewal, and validate direct cloud adapters against real accounts.
- Defer mobile library UI and distribution. Keep playback rules reusable by the existing companion prototype.
- [ ] Verify the release build with two Apple Accounts, an Epson HDMI display and Atmos receiver, a non-Retina display, and a clean Mac. The local signed candidate and synthetic fixture results do not exercise those environments.
