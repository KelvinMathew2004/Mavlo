#!/bin/bash
set -euo pipefail
if [ "$#" -ne 0 ] && [ "$#" -ne 3 ]; then
    echo "Usage: bash Tests/run-playback-fixtures.sh [DV5 DV7 DV8]" >&2; exit 1
fi
# Resolve user-supplied fixtures before changing directories.
if [ "$#" -eq 3 ]; then
    set -- "$(realpath "$1")" "$(realpath "$2")" "$(realpath "$3")"
fi
cd "$(dirname "$0")/.."
mpv_dir=${MAVLO_MPV_DIR:-"$PWD/.build/mpv"}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cat > "$work/embedded.srt" <<'SRT'
1
00:00:01,000 --> 00:00:04,000
Embedded fixture
SRT
cat > "$work/external.srt" <<'SRT'
1
00:00:01,000 --> 00:00:04,000
External fixture
SRT

ffmpeg -v error -f lavfi -i 'testsrc2=size=320x180:rate=24:duration=6' \
    -f lavfi -i 'sine=frequency=440:sample_rate=48000:duration=6' -i "$work/embedded.srt" \
    -map 0:v -map 1:a -map 2:s -c:v libx264 -pix_fmt yuv420p -c:a aac -c:s srt \
    -color_primaries bt709 -color_trc bt709 -colorspace bt709 "$work/sdr.mkv"
ffmpeg -v error -f lavfi -i 'testsrc2=size=320x180:rate=24:duration=2' \
    -vf setsar=3/4 -c:v libx264 -pix_fmt yuv420p "$work/anamorphic.mkv"
for mode in hdr10 hlg; do
    transfer=smpte2084
    extra=()
    if [ "$mode" = hdr10 ]; then
        extra=(-x265-params 'master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,50):max-cll=1000,400:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:log-level=error')
    else
        transfer=arib-std-b67
        extra=(-x265-params 'colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc:log-level=error')
    fi
    ffmpeg -v error -f lavfi -i 'testsrc2=size=320x180:rate=24:duration=2' \
        -c:v libx265 -pix_fmt yuv420p10le -color_primaries bt2020 -color_trc "$transfer" \
        -colorspace bt2020nc "${extra[@]}" "$work/$mode.mkv"
done
# Ordinary multichannel codec streams test decode-to-PCM, independently of HDMI bitstream support.
ffmpeg -v error -f lavfi -i 'aevalsrc=0.02|0.03|0.04|0.05|0.06|0.07:c=5.1:d=2:s=48000' \
    -f lavfi -i 'aevalsrc=0.02|0.03|0.04|0.05|0.06|0.07|0.08|0.09:c=7.1:d=2:s=48000' \
    -map 0:a -map 0:a -map 0:a -map 0:a -map 1:a \
    -c:a:0 ac3 -c:a:1 eac3 -c:a:2 truehd -c:a:3 dca -c:a:4 flac -strict experimental "$work/surround.mka"
clang -Wall -Wextra -Werror -I"$mpv_dir/include" Tests/PlaybackFixture.c \
    -L"$mpv_dir/build" -lmpv -Wl,-rpath,"$mpv_dir/build" -o "$work/playback-fixture"
"$work/playback-fixture" "$work/sdr.mkv" "$work/external.srt" "$work/anamorphic.mkv" "$work/hdr10.mkv" "$work/hlg.mkv" "$work/surround.mka" "$@"
