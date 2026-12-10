#!/bin/zsh
# Developer build of Timbre (this Mac's architecture, signed with Developer ID if present, not notarized).
#   tools/build.sh            build into build/Timbre.app
#   tools/build.sh --check    build, then run --selftest from the bundle
#   tools/build.sh --run      build and (re)start it in the background (no window stealing focus)
#   tools/build.sh --install  build, self-test, replace ~/Applications/Timbre.app, verify the signature, restart it
#   tools/build.sh --install-app path/to/Timbre.app
#                             no build: install an app that is already made (a release from tools/release.sh)
set -euo pipefail
cd "${0:A:h}/.."
source tools/common.sh

# install_app <path.app>: self-test it, replace ~/Applications/Timbre.app, verify the signature, restart it
install_app() {
  local src=$1 out st dest=$HOME/Applications/Timbre.app
  [[ -x "$src/Contents/MacOS/Timbre" ]] || { echo "! no app at $src"; exit 1; }
  out=$("$src/Contents/MacOS/Timbre" --selftest) && st=0 || st=$?
  print -r -- "$out" | grep -E "FAIL|selftest:" || true
  (( st == 0 )) || { echo "self-test failed, not installing"; exit 1; }
  pkill -x Timbre || true      # SIGTERM: the app quits normally and gives back any volume make-up
  for _ in {1..50}; do pgrep -x Timbre >/dev/null || break; sleep 0.1; done
  if pgrep -x Timbre >/dev/null; then echo "Timbre did not quit in 5 s, killing it"; pkill -9 -x Timbre || true; sleep 0.5; fi
  python3 -c 'import shutil,sys; shutil.rmtree(sys.argv[1], ignore_errors=True)' "$dest"
  mkdir -p "$HOME/Applications"
  ditto "$src" "$dest"
  codesign --verify --deep --strict "$dest" || { echo "signature check failed: $dest"; exit 1; }
  # right after replacing the bundle LaunchServices may answer -600 for a moment
  for _ in 1 2 3 4 5; do open -g "$dest" 2>/dev/null && break; sleep 1; done
  for _ in {1..50}; do pgrep -x Timbre >/dev/null && break; sleep 0.1; done
  local v=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$dest/Contents/Info.plist" 2>/dev/null)
  local b=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$dest/Contents/Info.plist" 2>/dev/null)
  pgrep -x Timbre >/dev/null && echo "→ installed and running: $dest, $v ($b)" || { echo "installed, but did not start: $dest"; exit 1; }
}

if [[ "${1:-}" == --install-app ]]; then
  install_app "${2:?--install-app takes the path of a Timbre.app}"
  exit 0
fi

# TIMBRE_CAPTURE=1 compiles in the developer's recording of the live sound (Sources/Audio/LiveCapture.swift,
# tools/capture.py). Off unless asked for: the app then has no code that writes sound to disk.
[[ "${TIMBRE_CAPTURE:-}" == 1 ]] && flags="-D LIVE_CAPTURE" || flags=""
SWIFT_FLAGS=$flags ARCHS=${ARCHS:-$(uname -m)} assemble_app build/Timbre.app
[[ -z "$flags" ]] || echo "→ with the live capture (TIMBRE_CAPTURE=1): a build for the bench, not for other people"
sign_app build/Timbre.app
echo "→ built build/Timbre.app $VERSION ($BUILD_NUMBER), signed: ${IDENTITY%%:*}"

case "${1:-}" in
  --check) build/Timbre.app/Contents/MacOS/Timbre --selftest ;;
  --install) install_app build/Timbre.app ;;
  --run)
    pkill -x Timbre || true
    for _ in {1..50}; do pgrep -x Timbre >/dev/null || break; sleep 0.1; done
    open -g build/Timbre.app
    ;;
esac
