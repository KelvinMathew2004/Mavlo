# Defuse

A native macOS movie player built for **Dolby Atmos passthrough over HDMI**. Defuse brings a local movie library, Trakt tracking and a projector-friendly player into one SwiftUI window. It embeds a patched build of libmpv.

## Build on a Mac

Tested on Apple silicon with macOS 27 and Xcode 27. Install the full Xcode app, select it as your active developer directory, and install [Homebrew](https://brew.sh/).

```sh
git clone https://github.com/KelvinMathew2004/Defuse.git
cd Defuse
brew install mpv ffmpeg meson ninja pkgconf luajit
bash build.sh
open Defuse.app
```

The build downloads a [pinned mpv revision](https://github.com/mpv-player/mpv/tree/412645e6e2cec228d6f3360e0e88f1f6bcdeddb1), applies [hdmi.patch](hdmi.patch), and compiles libmpv. Keep the Homebrew dependencies installed. Local thumbnails use FFmpeg at `/opt/homebrew/bin/ffmpeg`.

The default signing identity is Apple Development. Set `DEFUSE_SIGNING_IDENTITY` to select another identity. For local testing without a certificate, use `DEFUSE_SIGNING_IDENTITY=- bash build.sh`. Ad hoc signing can cause macOS to ask for permissions again after rebuilds.

## First movie

1. Press **⌘O** and select files or a folder. Names like `Movie Title (2024).mkv` and `Series Name S02E04.mp4` help with matching.
2. Open **Defuse → Settings** with **⌘,** to set subtitle languages, artwork and HDMI output.
3. Pick a title, then select **Play**. Defuse saves your position locally. The star lets you rate the title from 1 to 10.

## Dolby Atmos setup

Connect the Mac to a compatible receiver or soundbar over HDMI. In Settings, turn off **Use system audio** and enter the exact CoreAudio output name shown in macOS Sound settings. The default is `EPSON PJ`. If that name is absent, Defuse uses system audio. Choose the Atmos soundtrack from the audio menu and use the receiver for volume during passthrough.

| Source | CoreAudio carrier | Candidate format IDs |
| --- | --- | --- |
| Dolby Digital Plus / E-AC-3 | 192 kHz, 2 channels | `cc+3`, `cd+3`, `cec3` |
| Dolby TrueHD / MAT | 768 kHz, 2 channels | `mtc+`, `mtct` |

The channel counts describe the encoded transport. Atmos metadata must be present in the source. The [experimental CoreAudio workaround](https://github.com/mpv-player/mpv/issues/18783) relies on undocumented physical formats exposed by the entire HDMI chain. Carrier framing has been tested offline. End-to-end Atmos decoding remains unverified. Check the receiver’s incoming signal display during playback.

To inspect five seconds of a 48 kHz source without using the HDMI device, run `python3 check_transport.py "Movie.mkv" --track 0`. Track numbers start at zero.

## Controls

| Key | Action |
| --- | --- |
| Space | Play or pause |
| ← / → | Seek 10 seconds |
| F | Full screen |
| B | Toggle ambient glow |
| A / S | Cycle audio / subtitles |
| V | Toggle subtitles |
| Z / X | Move subtitles earlier / later |
| Q / Esc | Return to library |

Ambient glow mirrors, blurs and dims the top and bottom of widescreen video to fill the window. It works on square-pixel video wider than the window. Black bars encoded into the picture are part of the source. Text subtitles sit inside the picture. Embedded graphics and styled subtitle tracks can specify their own positions.

## Optional services

- **[TMDB](https://www.themoviedb.org/settings/api)** supplies posters, backdrops, descriptions and ratings. Enter an API read access token. This product uses the TMDB API but is not endorsed or certified by TMDB.
- **[Trakt](https://trakt.tv/oauth/applications)** supports automatic playback tracking and personal ratings. For a development app register `defuse://oauth/trakt`, enter the client ID and choose **Connect Trakt**. Sign-in uses PKCE. See [Trakt’s guidance](https://developer.trakt.tv/docs/pkce) for production redirects.
- **[OMDb](https://www.omdbapi.com/apikey.aspx)** supplies IMDb, Rotten Tomatoes and Metascore when available. IMDb ratings can also come from Cinemeta. The Trakt community score uses a configured Trakt client ID.

API secrets and sign-in tokens use macOS Keychain. With metadata services enabled, title searches and media IDs go to the relevant providers. Connecting Trakt enables playback and rating sync. Artwork, metadata, ratings, local thumbnails and a playback log are stored under `~/Library/Caches/Defuse`. The log can contain local paths. Review it before sharing.

## Credits

Playback uses [mpv](https://github.com/mpv-player/mpv), FFmpeg, libass and libplacebo. The project uses an AppKit OpenGL surface for libmpv rendering. Provider marks belong to their owners. Trakt and Rotten Tomatoes icons come from their Apple App Store listings, TMDB and Metacritic from their websites, and the IMDb wordmark from [Simple Icons](https://simpleicons.org/).
