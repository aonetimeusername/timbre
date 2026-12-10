#!/bin/zsh
# Release build of Timbre: universal binary, hardened runtime, notarized and stapled app,
# notarized disk image with a background, checks, checksum. Output in dist/.

#   NOTARY_PROFILE=<profile> tools/release.sh
# The profile is created once by a person: xcrun notarytool store-credentials <name> ...
# The disk image needs dmgbuild: python3 -m venv tools/.venv && tools/.venv/bin/pip install dmgbuild
set -euo pipefail
cd "${0:A:h}/.."
source tools/common.sh
PROFILE=${NOTARY_PROFILE:?set NOTARY_PROFILE to your notarytool keychain profile}
WORK=build/release
APP=$WORK/Timbre.app
DMGBUILD=${DMGBUILD:-tools/.venv/bin/dmgbuild}

[[ "$IDENTITY" != - ]] || { echo "! a Developer ID Application certificate is needed for a release"; exit 1; }
[[ -x "$DMGBUILD" ]] || { echo "! dmgbuild not found at $DMGBUILD (see the header of this script)"; exit 1; }
rm -rf "${WORK:?}" dist
mkdir -p "$WORK" dist

SWIFT_FLAGS= ARCHS="arm64 x86_64" assemble_app "$APP"
lipo -info "$APP/Contents/MacOS/Timbre"
# the developer's recording of the live sound must not ship: any local process could ask for it
if strings "$APP/Contents/MacOS/Timbre" | grep -q "capture: recording"; then     # its log line (a short literal such as the file's name is not in the strings)
  echo "! the release build holds the live capture (LIVE_CAPTURE is set somewhere)"; exit 1
fi
"$APP/Contents/MacOS/Timbre" --selftest | tail -1
arch -x86_64 "$APP/Contents/MacOS/Timbre" --selftest | tail -1      # the Intel slice too (Rosetta)
sign_app "$APP" --release
codesign --verify --deep --strict --verbose=1 "$APP"
# a release must not carry debugging rights or this machine's paths
if codesign -d --entitlements - "$APP" 2>/dev/null | grep -q get-task-allow; then echo "! get-task-allow in a release"; exit 1; fi
if LC_ALL=C strings -a "$APP/Contents/MacOS/Timbre" | grep -q -F "$HOME"; then echo "! the binary carries $HOME"; exit 1; fi

notarize() {  # notarize <file> <log name>
  local out=$WORK/$2.txt
  xcrun notarytool submit "$1" --keychain-profile "$PROFILE" --wait | tee "$out"
  if ! grep -q "status: Accepted" "$out"; then
    local id=$(awk '/^  id:/ {print $2; exit}' "$out")
    [[ -n "$id" ]] && xcrun notarytool log "$id" --keychain-profile "$PROFILE" "$WORK/$2-log.json" || true
    echo "! notarization of $1 failed, see $WORK/$2-log.json"
    exit 1
  fi
}

echo "→ notarizing the app"
ditto -c -k --keepParent "$APP" "$WORK/Timbre-app.zip"
notarize "$WORK/Timbre-app.zip" notary-app
xcrun stapler staple "$APP"

echo "→ disk image"
"$APP/Contents/MacOS/Timbre" --snapshot "$WORK/dmg" dmg-background >/dev/null
cp "$WORK/dmg/dmg-background-dark.png" "$WORK/bg@2x.png"
sips -z 400 600 "$WORK/bg@2x.png" --out "$WORK/bg.png" >/dev/null
tiffutil -cathidpicheck "$WORK/bg.png" "$WORK/bg@2x.png" -out "$WORK/bg.tiff" >/dev/null
"$DMGBUILD" -s tools/dmg_settings.py -D app="$APP" -D background="$WORK/bg.tiff" \
  -D volume_icon=Resources/AppIcon.icns "Timbre" dist/Timbre.dmg
codesign --sign "$IDENTITY" --timestamp dist/Timbre.dmg
notarize dist/Timbre.dmg notary-dmg
xcrun stapler staple dist/Timbre.dmg

echo "→ checks"
spctl --assess --type execute --verbose=2 "$APP"
spctl --assess --type open --context context:primary-signature --verbose=2 dist/Timbre.dmg
xcrun stapler validate dist/Timbre.dmg
cp dist/Timbre.dmg "dist/Timbre-$VERSION.dmg"
(cd dist && shasum -a 256 Timbre.dmg "Timbre-$VERSION.dmg" > SHA256SUMS.txt)
ls -la dist
# dist/ and build/release are wiped by the next run: keep this version where the developer keeps private files
if [[ -d Local ]]; then
  keep=Local/release-$VERSION
  mkdir -p "$keep"
  cp dist/Timbre.dmg "dist/Timbre-$VERSION.dmg" dist/SHA256SUMS.txt "$keep/"
  python3 -c 'import shutil,sys; shutil.rmtree(sys.argv[1], ignore_errors=True)' "$keep/Timbre.app"
  ditto "$APP" "$keep/Timbre.app"
  echo "→ kept in $keep (tools/same-as.py --old $keep/Timbre.app)"
fi
echo "→ release $VERSION ready in dist/"
