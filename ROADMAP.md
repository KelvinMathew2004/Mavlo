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
- [ ] Test Dolby Vision profile 5, 7, and 8 fixtures and document any profile-specific fallback.
- [x] Add an automated libmpv fixture suite for seek, pause, resume, subtitles, and changing aspect ratio.
- [x] Automate repeated PiP entry and return with a graphical playback session. Verified three native AVKit cycles on the Mac’s 2× display, including immediate closure and re-entry.
- [ ] Run the Developer ID release with the provisioning profile and notarization enabled. Install the final DMG on a clean Mac without Homebrew.
- [ ] Verify SharePlay start, late join, resync, and missing titles on two Apple Accounts. Verify Shazam catalog matching in the same release build.
- [x] Generate an inventory of bundled dependency versions, installed license notices, and source links during DMG packaging.
- [ ] Review any incomplete upstream notices before distributing a signed release.
- [x] Add a user-initiated diagnostic export for failures. Redact file paths and credentials by default.

## P1 · Library and theater usability

- [x] Expand Stream Info into a panel with separate source, rendering, display, output, and dropped-frame details.
- [x] Add a TMDB search and manual match picker with a way to restore automatic matching.
- [x] Show resolution, HDR mode, audio format, and file size for inspected local files in the existing Versions picker.
- [x] Let users name distinct cuts, choose a preferred version, and keep progress separate for different edits of a movie.
- [x] Add preview and confirmation for applying a corrected TV match to an entire show.
- [x] Add library backup and restore for source locations, playback settings, pinned matches, and local watch state. Keep credentials out of backups and let users reconnect restored sources.
- [x] Add custom collections per viewer.
- [x] Save and reapply live Library filters per viewer.
- [x] Add optional Home shelves with viewer-specific order, visibility, and a reset to the original layout.
- [x] Add a setup assistant using the existing calibration pattern, audio routing, and diagnostics.
- [x] Save per-display cinema presets for SDR projection, OLED, and laptop playback.
- [x] Add playback shortcut editing with conflict detection and a reset action.
- [x] Add customizable playback gestures with a reset action.
- [x] Improve keyboard focus, accessible labels and adjustable playback controls, with reduced-motion and increased-contrast options.
- [ ] Perform a full hands-on VoiceOver and projector viewing-distance audit.
- [x] Add opt-in automatic GitHub checks, verified Developer ID disk image downloads, and a user-approved installation path.

## P2 · Media server and offline reliability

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
- [x] [Prototype a native Apple TV companion and evaluate the shared iPad and iPhone app](Companion/README.md).
- [ ] Verify the Apple TV companion on tvOS hardware and expand the shared catalogue and media capabilities.
- [x] [Evaluate extension boundaries for subtitle and metadata providers](Companion/PROVIDER_EXTENSIONS.md).
