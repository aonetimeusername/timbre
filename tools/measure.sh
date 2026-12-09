#!/bin/zsh
# What Timbre does to a standard set of tracks, one compact block per track. For quick before/after checks.
#   tools/measure.sh --kind speaker --size medium                 (defaults: --adaptive --volume-db -20, 30 s from 0:45)
#   tools/measure.sh --kind headphones --set spatial=0.8 --curve   (any --render option; later ones win)
#   MEASURE_LINES='loudness|settled' tools/measure.sh ...          (which report lines to keep; default: the useful ones)
# Tracks: Local/tracks.txt (one path per line, ~ allowed, # comments), or TRACKS="a.mp3:b.mp3".
set -euo pipefail
cd "${0:A:h}/.."
bin=build/Timbre.app/Contents/MacOS/Timbre
[[ -x $bin ]] || { echo "no build: run tools/build.sh first"; exit 1; }
if [[ -n ${TRACKS:-} ]]; then
  tracks=(${(s.:.)TRACKS})
else
  [[ -f Local/tracks.txt ]] || { echo "no tracks: put paths in Local/tracks.txt or set TRACKS=a.mp3:b.mp3"; exit 1; }
  tracks=(${(f)"$(grep -v '^\s*#' Local/tracks.txt | grep -v '^\s*$')"})
fi
keep=${MEASURE_LINES:-'^(loudness|peak|settled|params|curve|bands|side|stereo)'}
out=$(mktemp -d)
trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1], ignore_errors=True)" "$out"' EXIT
for t in $tracks; do
  f=${~t}
  [[ -f $f ]] || { echo "missing track: $f"; continue; }
  echo "=== ${f:t:r}"
  $bin --render "$f" "$out/x.wav" --adaptive --volume-db -20 --start 45 --seconds 30 "$@" | grep -E "$keep" || true
done
