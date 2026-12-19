# Dolby Vision playback fixtures

Download these small FFmpeg FATE files into one temporary directory. They are test inputs and are kept outside the app and repository.

| Case | Source | SHA-256 |
| --- | --- | --- |
| Profile 5 | [dovi-p5.mp4](https://fate-suite.ffmpeg.org/mov/dovi-p5.mp4) | `11fe599fd77e31e26fbf855bae1cd9931df9f261a0a7b1dce9fad9b236677c4b` |
| Profile 7 with separate enhancement track | [dovi-p7.mp4](https://fate-suite.ffmpeg.org/mov/dovi-p7.mp4) | `7e4b69c90f8b1ec8a284d2610ab465fded5751f34a50e56129bcf152d8943c79` |
| Profile 7 with HEVC enhancement configuration | [dovi-p7-hvce.mp4](https://fate-suite.ffmpeg.org/mov/dovi-p7-hvce.mp4) | `67baddaf158bc96c0c7955ca8894e92632df5ccca85bc68733f92f5f9fa7caaa` |
| Profile 8.1 with PQ base layer | [dovi-p81.mp4](https://fate-suite.ffmpeg.org/mov/dovi-p81.mp4) | `3313278f3dc49b0b3680ec7c3d72622ec0a770faff9721c5842aaf899d5471c5` |
| Profile 8.4 with HLG base layer | [dv84.mov](https://fate-suite.ffmpeg.org/hevc/dv84.mov) | `aaa9289a9755eaebd9962204f24a6acf8a19ff104657a3a79b6b1fa672993721` |

From a logged-in graphical session, run `bash Tests/run-dolby-vision-fixtures.sh <fixture-directory>` after building Mavlo. Set `MAVLO_FIXTURE_BACKGROUND=1` to keep the fixture window behind the current app. The test checks the production metadata analyzer and that the embedded video surface emits a frame when targeting SDR. For headless track and decoder verification, run `bash Tests/run-playback-fixtures.sh <dovi-p5.mp4> <dovi-p7-hvce.mp4> <dovi-p81.mp4>`.

The separate-track sample puts its configuration only on the enhancement stream. Mavlo now reports source Profile 7 while its normal embedded playback still renders the base picture. The graphical test establishes frame output. Reference colors, HDR display output, and full enhancement-layer reconstruction require further testing.
