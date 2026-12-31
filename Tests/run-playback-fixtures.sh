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

# Put the aspect changes inside a single GOP to exercise frame-accurate cropping.
ffmpeg -v error -f lavfi -i 'color=lime:s=480x360:r=24:d=1,pad=640:360:80:0' \
    -f lavfi -i 'color=lime:s=640x272:r=24:d=1,pad=640:360:0:44' \
    -f lavfi -i 'color=lime:s=640x360:r=24:d=1' \
    -filter_complex '[0:v][1:v][2:v]concat=n=3:v=1:a=0' \
    -c:v libx264 -g 72 -sc_threshold 0 "$work/scene-crop.mkv"
"$work/playback-fixture" --scene-crop "$work/scene-crop.mkv"

# The dark picture above and below the horizon is not part of the matte.
ffmpeg -v error -f lavfi -i 'color=black:s=640x360:r=25:d=1' \
    -vf "geq=lum='if(between(X,50,589),if(between(Y,130,229),85,21+N),16)':cb=128:cr=128" \
    -c:v libx264 -qp 0 -pix_fmt yuv420p "$work/dark-fade.mkv"
"$work/playback-fixture" --dark-fade "$work/dark-fade.mkv"

# One edge goes dark behind a fixed matte as the curtains close.
ffmpeg -v error -f lavfi -i 'color=black:s=640x360:r=25:d=1' \
    -vf "geq=lum='if(between(Y,21,338),if(gt(Y,338-min(N*5,94)),18,85),16)':cb=128:cr=128" \
    -c:v libx264 -qp 0 -pix_fmt yuv420p "$work/curtain.mkv"
"$work/playback-fixture" --curtain "$work/curtain.mkv"

# Sparse lights emerge before the edges become measurable.
ffmpeg -v error -f lavfi -i 'color=black:s=640x360:r=20:d=1.6' \
    -vf "geq=lum='16+160*if(lt(N,5),between(Y,20,339),if(lt(N,20),gte(N,10)*between(X,250,254)*between(Y,190,195),between(X,50,589)))':cb=128:cr=128" \
    -c:v libx264 -qp 0 -pix_fmt yuv420p "$work/fade-preview.mkv"
"$work/playback-fixture" --fade-preview "$work/fade-preview.mkv"

# One-second steps cover long static cards, a fade, a confined roll and
# two minutes of changing line widths reaching into the original matte.
card='between(X,100,539)*between(Y,80,279)*lt(mod(Y-80,24),5)*lt(mod(X,12),6)'
roll='between(X,80+mod(N,5)*10,559-mod(N,5)*10)*gt(abs(X-320),12)*lt(mod(Y+N*5,20),6)*lt(mod(X,12),6)'
picture='if(eq(N,130),between(X,80,559),if(eq(N,129),1,between(Y,46,313)))'
ffmpeg -v error -f lavfi -i 'color=black:s=640x360:r=1:d=134' \
    -vf "geq=lum='16+200*if(between(N,1,127),if(lt(N,5),lt(N,4)*($card),($roll)*if(eq(N,5),between(Y,46,313),1)),$picture)':cb=128:cr=128" \
    -c:v libx264 -qp 0 -pix_fmt yuv420p "$work/credits.mkv"
"$work/playback-fixture" --credits "$work/credits.mkv"

# Width opens by two pixels per edge per frame, followed by a hard cut to
# very wide letterboxing that opens vertically by eight pixels per edge.
left='if(eq(N,11),1,if(lt(N,12),max(0,16-2*max(0,N-3)),0))'
# Exercise single-pixel movement, a hold, a reversal and a one-frame
# dark band inside a shot with persistent letterboxing.
top='if(gte(N,34),if(eq(N,51),60,if(lt(N,44),min(18,12+N-34),max(12,18-(N-44)))),if(eq(N,31),1,if(gte(N,12),max(0,112-8*max(0,N-15)),0)))'
ffmpeg -v error -f lavfi -i 'color=white:s=640x360:r=25:d=2.32' \
    -vf "geq=lum='if(between(X,$left,W-1-($left))*between(Y,$top,H-1-($top)),220,16)':cb=128:cr=128" \
    -c:v libx264 -pix_fmt yuv420p -g 50 -sc_threshold 0 "$work/crop-ramp.mkv"
swiftc LiveLetterbox.swift MovieCropTimeline.swift MovieSceneCropMap.swift MovieCacheRetention.swift Tests/MovieCropTimelineTests.swift -o "$work/frame-map"
map=$("$work/frame-map" --ramp "$work/crop-ramp.mkv")
"$work/playback-fixture" --crop-ramp "$work/crop-ramp.mkv" "$map"

# A 1-pixel matte at 4K disappears if the detector downsamples first.
ffmpeg -v error -f lavfi -i 'color=white:s=3838x2158:r=25:d=0.16' \
    -vf 'format=yuv444p,pad=3840:2160:0:1:black,format=yuv420p' \
    -c:v libx264 -preset ultrafast -crf 12 "$work/thin-4k.mkv"
map=$("$work/frame-map" --ramp "$work/thin-4k.mkv")
[[ "$map" == '3840,2160,30.0;0.0,0,1,2,1' ]]
echo "PASS: native-resolution scan preserves a one-pixel matte on 4K footage"

ffmpeg -v error -f lavfi -i 'color=white:s=320x240:r=2:d=65' -c:v libx264 "$work/sparse.mkv"
"$work/frame-map" --sparse "$work/sparse.mkv"
