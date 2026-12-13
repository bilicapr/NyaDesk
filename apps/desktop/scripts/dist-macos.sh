#!/usr/bin/env bash
# Build a macOS .app bundle from the Flutter runner and package it as a .dmg and a .zip.
#
# The Flutter runner produces Contents/MacOS/NyaDesk with Frameworks/ and
# Resources/ already populated. The Go daemon, the Rust host and the Rust core
# are installed next to that executable, which is exactly where the shell looks
# for its helpers when NYADESK_BIN_DIR is unset.
#
# Requires: Xcode command line tools, CocoaPods, Go, Rust and a Flutter SDK.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

if [[ $(uname -s) != Darwin ]]; then
  echo "[dist-macos] this script must run on macOS" >&2
  exit 1
fi

version=$(tr -d '[:space:]' < VERSION)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "[dist-macos] invalid version in VERSION" >&2
  exit 1
}

arch=$(uname -m)
build_dir=${BUILD_DIR:-$root/build-macos}
bundle="dist/NyaDesk.app"
stage="dist/.macos-stage"
app="../nyadesk_ui/build/macos/Build/Products/Release/NyaDesk.app"

echo "[dist-macos] NyaDesk $version ($arch)"

rm -rf "$bundle" "$stage" "$build_dir"
mkdir -p "$build_dir" dist
build_dir=$(cd "$build_dir" && pwd)

# ---- compile ----------------------------------------------------------------
(cd ../network && go build -trimpath -ldflags "-s -w" -o "$build_dir/nyadesk-net" ./cmd/nyadesk-net)
cargo build --locked --release -p nyadesk-core -p nyadesk-host --manifest-path ../core/Cargo.toml --target-dir "$build_dir/cargo"

# Flutter shells out to CocoaPods for plugin pods; there are none today, but the
# tool still refuses to build when the pod toolchain is missing.
(cd ../nyadesk_ui && flutter build macos --release)

[[ -d $app ]] || {
  echo "[dist-macos] flutter did not produce $app" >&2
  exit 1
}

# ---- assemble the bundle ----------------------------------------------------
cp -R "$app" "$bundle"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"

exe="$bundle/Contents/MacOS/NyaDesk"
[[ -x $exe ]] || {
  echo "[dist-macos] $exe is missing from the Flutter bundle" >&2
  exit 1
}

install -m 0755 "$build_dir/nyadesk-net" "$bundle/Contents/MacOS/nyadesk-net"
install -m 0755 "$build_dir/cargo/release/nyadesk-host" "$bundle/Contents/MacOS/nyadesk-host"
install -m 0755 "$build_dir/cargo/release/libnyadesk_core.dylib" "$bundle/Contents/MacOS/libnyadesk_core.dylib"

/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $version" "$bundle/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $version" "$bundle/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName NyaDesk" "$bundle/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName NyaDesk" "$bundle/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier org.nyadesk.desktop" "$bundle/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion 13.0" "$bundle/Contents/Info.plist" 2>/dev/null ||
  /usr/libexec/PlistBuddy -c "Add :LSMinimumSystemVersion string 13.0" "$bundle/Contents/Info.plist"

# The Rust dylib is referenced as @rpath/libnyadesk_core.dylib; the bundle puts
# it next to the executable, so add that rpath.
install_name_tool -add_rpath @executable_path "$exe" 2>/dev/null || true
# The host links ScreenCaptureKit, which drags in the Swift runtime. Those
# dylibs live in the dyld shared cache under /usr/lib/swift and are referenced
# as @rpath/, but nothing adds that directory to the search path for a
# non-Swift-built binary, so the host dies at startup with
# "Library not loaded: @rpath/libswiftCore.dylib" unless it is added here.
install_name_tool -add_rpath /usr/lib/swift "$bundle/Contents/MacOS/nyadesk-host" 2>/dev/null || true

# ---- sign -------------------------------------------------------------------
# Ad-hoc is the only option without a Developer ID, and Apple silicon refuses to
# run an unsigned arm64 binary at all. codesign seals a bundle only after every
# nested code object is signed, and it treats anything under Contents/MacOS or
# Contents/Frameworks as nested code, so sign innermost first and let a failure
# abort the package: an unsigned dmg that cannot launch is worse than no dmg.
if command -v codesign >/dev/null; then
  sign() {
    codesign --force --sign - --timestamp=none "$1" || {
      echo "[dist-macos] codesign failed for $1" >&2
      exit 1
    }
  }
  if [[ -d $bundle/Contents/Frameworks ]]; then
    while IFS= read -r -d '' fw; do sign "$fw"; done \
      < <(find "$bundle/Contents/Frameworks" -maxdepth 2 -name '*.framework' -print0)
    while IFS= read -r -d '' lib; do sign "$lib"; done \
      < <(find "$bundle/Contents/Frameworks" \( -name '*.dylib' -o -name '*.so' \) -print0)
  fi
  while IFS= read -r -d '' lib; do sign "$lib"; done \
    < <(find "$bundle/Contents/MacOS" \( -name '*.dylib' -o -name '*.so' \) -print0)
  for helper in nyadesk-net nyadesk-host; do
    [[ -f $bundle/Contents/MacOS/$helper ]] && sign "$bundle/Contents/MacOS/$helper"
  done
  sign "$bundle"
  codesign --verify --deep --strict "$bundle" || {
    echo "[dist-macos] the signed bundle does not verify" >&2
    exit 1
  }
fi

# ---- package ----------------------------------------------------------------
mkdir -p dist "$stage"
cp -R "$bundle" "$stage/NyaDesk.app"
ln -s /Applications "$stage/Applications"

dmg="dist/NyaDesk-${version}-macos-${arch}.dmg"
rm -f "$dmg"
hdiutil create -volname "NyaDesk ${version}" -srcfolder "$stage" -ov -format UDZO "$dmg"

zip="dist/NyaDesk-${version}-macos-${arch}.zip"
rm -f "$zip"
(cd dist && zip -qry "$(basename "$zip")" NyaDesk.app)

rm -rf "$stage"
echo "[dist-macos] $dmg"
echo "[dist-macos] $zip"
ls -la "$dmg" "$zip"
