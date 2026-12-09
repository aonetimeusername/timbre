#!/bin/zsh
# Contact sheet: tools/sheet.sh out.png a.png b.png ...  (side by side, top aligned, grey gaps; needs ffmpeg)
set -e
out=$1; shift
n=$#
[[ $n -ge 1 ]] || { echo "usage: tools/sheet.sh out.png a.png [b.png ...]"; exit 2; }
inputs=(); pads=""; i=0
maxh=0
for f in "$@"; do
  h=$(ffprobe -v error -select_streams v:0 -show_entries stream=height -of csv=p=0 "$f")
  (( h > maxh )) && maxh=$h
done
for f in "$@"; do
  inputs+=(-i "$f")
  pads+="[$i:v]pad=iw+24:$maxh:0:0:color=gray[p$i];"
  i=$((i+1))
done
labels=""; for j in $(seq 0 $((n-1))); do labels+="[p$j]"; done
ffmpeg -v error -y "${inputs[@]}" -filter_complex "${pads}${labels}hstack=inputs=$n" "$out"
echo "$out"
