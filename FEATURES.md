# Mavlo feature guide

## Bento design prompt

Create a dark Apple Silicon Mac app feature bento for **Mavlo**, a cinema-focused video player and library. Use charcoal glass panels, subtle orange accents, and crisp type. Make the library and widescreen playback the largest tiles, then spotlight surround audio, original-file SharePlay, and smart subtitles. Use original or supplied imagery and Mavlo’s own interface. Keep each tile to a short label and one line. Pick 12–16 from this list for one layout or split them across two layouts.

Use **compatible HDMI gear** beside the Atmos tile and **direct connection required** beside SharePlay. Use **projector tone mapping** and **Dolby Vision playback** as labels. Keep receiver verification, reference-color claims, and phone or TV app availability out of the diagram.

## Hero tiles

| Tile | One-line caption | Visual |
| --- | --- | --- |
| **Your movie library** | Movies and shows with artwork, editions, collections, and watch progress. | An original poster wall with one featured title |
| **Cinema on your Mac** | Native 4K playback with HDR, projector modes, and streamlined controls. | A widescreen frame with an orange seek bar |
| **HDMI Dolby Atmos** | DD+ and TrueHD Atmos passthrough paths on compatible HDMI gear. | Mac → HDMI → receiver or soundbar |
| **Share the original** | Invite a friend through SharePlay and stream the original file over a direct connection. | Two Macs linked by a single play icon |
| **Subtitles that fit** | Find, sync, style, and translate subtitles with tools built into the player. | Two readable subtitle lines over a still |

## Picture and projection

| Tile | One-line caption |
| --- | --- |
| Hardware-accelerated playback | VideoToolbox decoding and Metal rendering for supported formats. |
| HDR and Dolby Vision playback | HDR10, HLG, and supported Dolby Vision sources. |
| Projector tone mapping | Map HDR to SDR with dark-room and bright-room presets. |
| Display-specific cinema settings | Save different picture settings for the Mac, TV, and projector. |
| Frame-rate matching | Match compatible displays to the source cadence. |
| Ambient Glow | Create a soft, blurred extension of the picture beyond the video frame. |
| Scene-aware black-bar detection | Crop stable baked-in bars and expand again when the picture uses a taller frame. |
| Upscaling and calibration | MetalFX upscaling, 3D LUTs, and a PLUGE test pattern. |

## Audio and listening

| Tile | One-line caption |
| --- | --- |
| Surround sound | Multichannel 5.1 and 7.1 PCM, with encoded output on compatible HDMI routes. |
| AirPods Spatial Audio | Spatial playback and head tracking with compatible devices and tracks. |
| Dialogue enhancement | Bring voices forward with adjustable speech emphasis on decoded audio. |
| Preferred audio languages | Prioritize the film’s original language when it is on your list. |
| Audio sync calibration | Use a flash-and-tone test and save delay by audio output. |
| EQ and headphones | Per-device 10-band EQ, AutoEQ import, crossfeed, and headphone virtualization. |
| DAC mode | Dedicated output mode for compatible USB and Thunderbolt DACs. |
| Loudness normalization | Keep playback levels more consistent between titles. |

## Subtitles and scene navigation

| Tile | One-line caption |
| --- | --- |
| Automatic subtitle downloads | Find matching OpenSubtitles tracks in your preferred languages. |
| Readable track names | Show language names in the picker and clean up recognized encoding glitches. |
| Subtitle timing tools | Adjust offsets and use speech-based synchronization for supported tracks. |
| Two subtitle tracks | Show two languages together or use forced-only tracks. |
| Saved subtitle styles | Reuse sizes, positions, and contrast settings across movies. |
| On-device captions | Generate or translate captions with supported on-device models and languages. |
| What Did They Say? | Jump back briefly and show subtitles for the replay. |
| Find dialogue | Search caption text to get back to a line. |
| Chapters and bookmarks | Browse chapter thumbnails, save scenes, or loop a chosen segment. |
| Credits-aware finish time | Show when credits start when the marker and bonus-scene metadata support it. |

## Library and watch history

| Tile | One-line caption |
| --- | --- |
| Artwork and ratings | TMDB posters and title art, with optional ratings from connected providers. |
| Manual metadata correction | Fix a movie match or apply a corrected show match to multiple episodes. |
| Movie editions | Group theatrical cuts, remuxes, and other versions with separate local progress. |
| Favorites and Watchlist | Keep shortlists close at hand. |
| Custom collections | Build your own shelves for franchises, directors, or movie nights. |
| Smart filters | Save live searches based on genre, quality, runtime, or watch status. |
| Custom Home sections | Reorder shelves and choose which ones appear. |
| Viewer profiles | Keep viewing preferences and progress separate, with maturity filters. |
| Private folders | Use Touch ID to unlock protected library folders. |
| Trakt integration | Scrobble viewing and sync supported watch history and ratings. |
| Mac continuity | Resume across signed-in Macs with iCloud watch progress. |
| Library backup | Export and restore settings, library references, and local history. |

## Sources, downloads, and devices

| Tile | One-line caption |
| --- | --- |
| Files and discs | Play common formats such as MKV and MP4, plus supported Blu-ray and DVD sources. |
| Media server libraries | Browse and play Plex, Jellyfin, and Emby libraries. |
| NAS and network sources | Open SMB and WebDAV libraries, direct URLs, and playlists. |
| Persistent offline downloads | Resume transfers and browse cached server libraries offline. |
| Storage controls and sidecars | Cap download storage and save available subtitle sidecars. |
| Playback delivery info | See whether a server reports Direct Play, Direct Stream, or Transcode. |
| Reconnect and catch up | Recover supported interrupted streams and sync queued watch changes. |
| Cast to a TV | AirPlay, Chromecast, and DLNA on supported setups. |
| iPhone couch remote | Scan a QR code to control Mac playback from your phone’s browser. |

## Controls and tools

| Tile | One-line caption |
| --- | --- |
| Custom playback HUD | Drag controls into place around a fixed Play/Pause button. |
| Your shortcuts and gestures | Set keyboard and trackpad controls, including a 2× playback hold. |
| Native Picture in Picture | Keep a floating macOS video window while you work. |
| Playback queue and playlists | Rearrange, shuffle, repeat, import, and export local playlists. |
| Screenshots and clips | Save stills or export a selected clip. |
| Lossless remux and audio export | Copy compatible streams into MKV or extract audio to M4A. |
| Shazam song ID | Identify music during playback. |
| Playback diagnostics | Inspect the decoder, display refresh so trate, audio route, and dropped frames. |
| Media integrity checks | Scan supported local or downloaded files for decode errors. |
| Accessibility | Keyboard adjuslabels, reduced motion, and persistent controls. |
