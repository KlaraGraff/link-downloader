#!/bin/bash
# Run in a disposable guest from the repository root.
set -euo pipefail
[[ $(sysctl -n hw.model) == VirtualMac* && $(sysctl -n kern.hv_vmm_present) == 1 ]]
root=/private/tmp/link-player-fixture
mkdir -m 700 "$root"
mkdir "$root/弹幕数据"
export PATH="$PWD/ffmpeg:$PATH"
cd "$root"

clip() {
    ffmpeg -nostdin -hide_banner -loglevel warning -f lavfi -i "testsrc2=size=$2:rate=30" \
        -vf "$3" -t 29 -an -c:v h264_videotoolbox -b:v 2M "$1.mp4"
}

# Timestamp above the moving test pattern.
clip 'A.v2 中文 (2)' 960x540 "drawbox=x=0:y=0:w=iw:h=40:color=black:t=fill,drawtext=fontfile=/System/Library/Fonts/Helvetica.ttc:text='%{pts}':fontsize=30:fontcolor=white"
clip portrait 540x960 null
clip 'copy [弹幕版]' 960x540 'drawtext=fontfile=/System/Library/Fonts/Helvetica.ttc:text=BURNED:fontsize=64:fontcolor=yellow:x=100:y=100'
cp 'A.v2 中文 (2).mp4' missing.mp4
cp missing.mp4 broken.mp4
for file in *.mp4; do
    ffprobe -v error -show_entries stream=codec_type,codec_name,duration -of csv "$file"
    [[ $(ffprobe -v error -show_entries stream=codec_type,codec_name -of csv=p=0 "$file") == h264,video ]]
done
printf 'invalid container' > invalid.mp4
printf '<i><d>' > 弹幕数据/broken.xml
awk 'BEGIN {
    print "<i>"
    for (i=0; i<1160; i++) {
        mode=(i%40==0 ? 5 : i%40==2 ? 4 : i%10==4 ? 6 : 1)
        printf "<d p=\"%.3f,%d,25,16777215,0,0,0,%d,1\">UP-%d</d>\n", i/40,mode,i,i
    }
    print "</i>"
}' > '弹幕数据/A.v2 中文 (2).xml'
for name in portrait 'copy [弹幕版]'; do
    cp '弹幕数据/A.v2 中文 (2).xml' "弹幕数据/$name.xml"
done
