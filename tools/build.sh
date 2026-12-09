#!/bin/zsh
# Developer build of Timbre (this Mac's architecture, signed with Developer ID if present, not notarized).
#   tools/build.sh            build into build/Timbre.app
#   tools/build.sh --check    build, then run --selftest from the bundle
#   tools/build.sh --run      build and (re)start it in the background (no window stealing focus)
#   tools/build.sh --install  build, self-test, replace ~/Applications/Timbre.app, verify the signature, restart it
set -euo pipefail
cd "${0:A:h}/.."
source tools/common.sh

ARCHS=${ARCHS:-$(uname -m)} assemble_app build/Timbre.app
sign_app build/Timbre.app
echo "→ built build/Timbre.app $VERSION ($BUILD_NUMBER), signed: ${IDENTITY%%:*}"

case "${1:-}" in
  --check) build/Timbre.app/Contents/MacOS/Timbre --selftest ;;
  --install)
    out=$(build/Timbre.app/Contents/MacOS/Timbre --selftest) && st=0 || st=$?
    print -r -- "$out" | grep -E "FAIL|selftest:" || true
    (( st == 0 )) || { echo "self-test failed, not installing"; exit 1; }
    dest=$HOME/Applications/Timbre.app
    pkill -x Timbre || true      # SIGTERM: the app quits normally and gives back any volume make-up
    for _ in {1..50}; do pgrep -x Timbre >/dev/null || break; sleep 0.1; done
    if pgrep -x Timbre >/dev/null; then echo "Timbre did not quit in 5 s, killing it"; pkill -9 -x Timbre || true; sleep 0.5; fi
    python3 -c 'import shutil,sys; shutil.rmtree(sys.argv[1], ignore_errors=True)' "$dest"
    mkdir -p "$HOME/Applications"
    ditto build/Timbre.app "$dest"
    codesign --verify --deep --strict "$dest" || { echo "signature check failed: $dest"; exit 1; }
    # right after replacing the bundle LaunchServices may answer -600 for a moment
    for _ in 1 2 3 4 5; do open -g "$dest" 2>/dev/null && break; sleep 1; done
    for _ in {1..50}; do pgrep -x Timbre >/dev/null && break; sleep 0.1; done
    pgrep -x Timbre >/dev/null && echo "→ installed and running: $dest" || { echo "installed, but did not start: $dest"; exit 1; }
    ;;
  --run)
    pkill -x Timbre || true
    for _ in {1..50}; do pgrep -x Timbre >/dev/null || break; sleep 0.1; done
    open -g build/Timbre.app
    ;;
esac
