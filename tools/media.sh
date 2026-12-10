#!/bin/zsh
# media.sh: the pictures README shows (docs/media), drawn again by the app itself, in English and Russian, light
# and dark. Run it when the panel or the settings look different, then look at `git diff --stat docs/media`.
#
#   tools/media.sh                  # from build/Timbre.app
#   tools/media.sh path/to/Timbre.app
set -euo pipefail
cd "${0:A:h}/.."
APP=${1:-build/Timbre.app}
BIN=$APP/Contents/MacOS/Timbre
[[ -x "$BIN" ]] || { echo "! no app at $APP (tools/build.sh first)"; exit 1; }
TMP=$(mktemp -d)
trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1], ignore_errors=True)" "$TMP"' EXIT

# picture in docs/media <- snapshot scene (Sources/UI/SnapshotScenes.swift)
typeset -A scenes=(panel-headphones panel-headphones  panel-new-output panel-newspeaker
                   settings-hearing settings-hearing  settings-sound settings-sound)
for lang in en ru; do
  TIMBRE_LANG=$lang "$BIN" --snapshot "$TMP/$lang" >/dev/null 2>&1
  for name scene in ${(kv)scenes}; do
    for theme in light dark; do
      [[ -f "$TMP/$lang/$scene-$theme.png" ]] || { echo "! the app drew no $scene-$theme ($lang)"; exit 1; }
      cp "$TMP/$lang/$scene-$theme.png" "docs/media/$name-$lang-$theme.png"
    done
  done
  sips -s format jpeg -s formatOptions 88 "$TMP/$lang/hero-dark.png" --out "docs/media/hero-$lang.jpg" >/dev/null
done
echo "→ docs/media redrawn from $APP"
git status --short docs/media 2>/dev/null || true
