#!/bin/zsh
# Blind A/B demo of any song, processed exactly like the live app, as small .m4a files in demo/:
#   tools/demo.sh song.mp3 laptop 45 30      -> demo/song.laptop.ab.m4a  the same 8 s four times: A B A B
#                                              demo/song.laptop.A.m4a / .B.m4a  the whole 30 s excerpt, one each
#                                              demo/song.laptop.key.txt  which one is Timbre (look after listening)
#   DEMO_TAG=wide tools/demo.sh song.mp3 laptop 45 30 --set spread=1   -> demo/song.laptop.wide.* (variants)
# Both versions play at the same loudness (BS.1770) and at most -1 dBTP; nothing is clipped. The excerpt starts at
# the given second (default 45) after up to 15 s of the song before it, so the app's auto level has settled.
# Kinds: laptop, headphones, speaker, external. Extra render options go after: --size small, --clip 6, --ab-seed 3.
# DEMO_OUT=dir/name puts the files at dir/name.*; DEMO_KEY=path moves the answer file elsewhere.
set -euo pipefail
cd "${0:A:h}/.."
[[ $# -ge 2 ]] || { sed -n 2,11p "$0"; exit 2; }
in=${1:A}; kind=$2; start=${3:-45}; secs=${4:-30}; shift $(( $# < 4 ? $# : 4 ))
[[ -f $in ]] || { echo "no such file: $in"; exit 1; }
[[ -x build/Timbre.app/Contents/MacOS/Timbre ]] || tools/build.sh >/dev/null
command -v ffmpeg >/dev/null || { echo "ffmpeg is needed for .m4a (brew install ffmpeg)"; exit 1; }
mkdir -p demo
name=$(basename "${in%.*}")
tmp=$(mktemp -d)
trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1], ignore_errors=True)" "$tmp"' EXIT
report=$(build/Timbre.app/Contents/MacOS/Timbre --render "$in" "$tmp/$name.wav" --kind "$kind" --start "$start" \
  --seconds "$secs" --adaptive --ab "$@") || { print -r -- "$report"; echo "render failed"; exit 1; }
print -r -- "$report" | grep -E "^(loudness|A/B)" || true
out=${DEMO_OUT:-"demo/$name.$kind${DEMO_TAG:+.$DEMO_TAG}"}
key=${DEMO_KEY:-$out.key.txt}
mkdir -p "${out:h}" "${key:h}"
for part in ab A B; do
  ffmpeg -v error -y -i "$tmp/$name.$part.wav" -c:a aac -b:a 256k "$out.$part.m4a"
done
cp "$tmp/$name.key.txt" "$key"
echo "→ $out.ab.m4a (A B A B), $out.A.m4a, $out.B.m4a; answer: $key"
