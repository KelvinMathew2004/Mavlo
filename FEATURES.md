# Mavlo feature guide

Mavlo is a native Apple Silicon media player designed for movie libraries and home theater. See the [user guide](GUIDE.md) for setup and playback instructions.

## Highlights

| Feature | Description |
| --- | --- |
| Movie library | Organize movies and shows with artwork, editions, collections, and watch progress. |
| Cinema playback | 4K playback with HDR, projector modes, and streamlined controls. |
| HDMI Dolby Atmos | DD+ and TrueHD Atmos passthrough paths on compatible HDMI equipment. |
| Original-file SharePlay | Invite a friend through SharePlay and stream the original file over a direct connection. |
| Smart subtitles | Find, sync, style, and translate subtitles with tools built into the player. |

## Picture and projection

| Feature | Description |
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

| Feature | Description |
| --- | --- |
| Surround sound | Multichannel 5.1 and 7.1 PCM, with encoded output on compatible HDMI routes. |
| AirPods Spatial Audio | Spatial playback and head tracking with compatible devices and tracks. |
| Dialogue enhancement | Bring voices forward with adjustable speech emphasis on decoded audio. |
| Preferred audio languages | Prioritize the film’s original language when it is on your list. |
| Audio sync calibration | Use a flash-and-tone test and save delay by audio output. |
| EQ and headphones | Per-device 10-band EQ, AutoEQ import, crossfeed, and headphone virtualization. |
| DAC mode | Dedicated output mode for compatible USB and Thunderbolt DACs. |
| Loudness normalization | Keep playback levels more consistent between titles. |
| Volume boost | Increase quiet decoded audio with peak limiting. |

## Subtitles and scene navigation

| Feature | Description |
| --- | --- |
| Automatic subtitle downloads | Find matching OpenSubtitles tracks in your preferred languages. |
| Readable track names | Show language names in the picker and clean up recognized encoding glitches. |
| Subtitle timing tools | Adjust offsets and use speech-based synchronization for supported tracks. |
| Two subtitle tracks | Show two languages together or use forced-only tracks. |
| Saved subtitle styles | Reuse sizes, positions, and contrast settings across movies. |
| On-device captions | Generate or translate captions with supported on-device models and languages. Automatically translate when OpenSubtitles lacks the preferred language and the required Apple languages are installed. |
| What Did They Say? | Jump back briefly and show subtitles for the replay. |
| Find dialogue | Search caption text to get back to a line. |
| Chapters and bookmarks | Browse chapter thumbnails, save scenes, or loop a chosen segment. |
| Credits-aware finish time | Show when credits start when the marker and bonus-scene metadata support it. |

## Library and watch history

| Feature | Description |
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

| Feature | Description |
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

| Feature | Description |
| --- | --- |
| Custom playback controls | Drag controls into place around fixed ten-second skip and Play/Pause buttons. |
| Your shortcuts and gestures | Set keyboard and trackpad controls, including a 2× playback hold. |
| Native Picture in Picture | Keep a floating macOS video window while you work. |
| Playback queue and playlists | Rearrange, shuffle, repeat, import, and export local playlists. |
| Screenshots and clips | Save stills or export a selected clip. |
| Lossless remux and audio export | Copy compatible streams into MKV or extract audio to M4A. |
| Shazam song ID | Identify music during playback. |
| Playback diagnostics | Inspect the decoder, display refresh rate, audio route, and dropped frames. |
| Media integrity checks | Scan supported local or downloaded files for decode errors. |
| Accessibility | Keyboard-adjustable controls, accessible labels, reduced motion, and persistent controls. |
