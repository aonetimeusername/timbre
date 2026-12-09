#!/bin/zsh
# Renders Resources/AppIcon.icns from tools/make_icon.swift.
set -euo pipefail
cd "${0:A:h}/.."
WORK=$(mktemp -d)
swiftc -O tools/make_icon.swift -o "$WORK/make_icon"
"$WORK/make_icon" "$WORK/icon.png"
SET="$WORK/AppIcon.iconset"
mkdir -p "$SET"
for s in 16 32 128 256 512; do
  sips -z $s $s "$WORK/icon.png" --out "$SET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) "$WORK/icon.png" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$SET" -o Resources/AppIcon.icns
cp "$WORK/icon.png" Resources/AppIcon-1024.png
echo "→ Resources/AppIcon.icns"
