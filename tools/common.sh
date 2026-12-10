# Shared by build.sh and release.sh. Expects to run from the repository root.
NAME=Timbre
BUNDLE_ID=${BUNDLE_ID:-studio.nazaroff.timbre}
VERSION=$(cat VERSION)
BUILD_NUMBER=$(git rev-list --count HEAD 2>/dev/null || echo 1)
MIN_MACOS=14.2

# Developer ID keeps macOS permissions (system audio, microphone) across rebuilds; without one, sign ad hoc.
IDENTITY=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application/ {print $2; exit}')}
[[ -n "$IDENTITY" ]] || IDENTITY=-

# assemble_app <path.app>; ARCHS="arm64 x86_64" for a universal binary.
assemble_app() {
  local app=$1
  local sources=(${(f)"$(find Sources -name '*.swift' | sort)"})
  local csources=(${(f)"$(find Core -name '*.c' | sort)"})
  rm -rf "${app:?}"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" build/obj
  local slices=()
  for arch in ${=ARCHS}; do
    echo "→ compiling $arch"
    local objs=()
    for c in $csources; do
      local o="build/obj/$(basename ${c%.c})-$arch.o"
      clang -O3 -std=c11 -Wall -Wextra -Wno-unused-parameter -arch $arch -mmacosx-version-min=$MIN_MACOS \
        -ICore/include -c "$c" -o "$o"
      objs+=("$o")
    done
    # SWIFT_FLAGS: extra compiler flags. TIMBRE_CAPTURE=1 tools/build.sh passes -D LIVE_CAPTURE (the developer's
    # recording of the live sound, Sources/Audio/LiveCapture.swift); a release is always built without it.
    swiftc -O -swift-version 5 -target "$arch-apple-macos$MIN_MACOS" -module-name Timbre ${=SWIFT_FLAGS:-} \
      -import-objc-header Core/include/tb_dsp.h "${sources[@]}" "${objs[@]}" -o "build/Timbre-$arch"
    slices+=("build/Timbre-$arch")
  done
  lipo -create "${slices[@]}" -output "$app/Contents/MacOS/Timbre"
  [[ -f Resources/AppIcon.icns ]] && cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
  for l in Resources/*.lproj(N); do cp -R "$l" "$app/Contents/Resources/"; done   # localized permission texts
  sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD_NUMBER/" -e "s/__BUNDLE_ID__/$BUNDLE_ID/" -e "s/__MIN_MACOS__/$MIN_MACOS/" \
    Resources/Info.plist > "$app/Contents/Info.plist"
}

# sign_app <path.app> [--release]: hardened runtime and a secure timestamp for notarization.
sign_app() {
  local app=$1
  if [[ "${2:-}" == --release ]]; then
    codesign --force --options runtime --timestamp --entitlements Resources/Timbre.entitlements --sign "$IDENTITY" "$app"
  else
    codesign --force --options runtime --timestamp=none --entitlements Resources/Timbre.entitlements --sign "$IDENTITY" "$app" >/dev/null 2>&1
  fi
}
