#!/usr/bin/env bash
# Build a macOS .app bundle and package it as a .dmg and a .zip.
#
# The bundle is assembled by hand rather than through MACOSX_BUNDLE so the
# Windows/Linux build trees keep their flat layout: the Qt client, the Go daemon
# and the Rust host all live in Contents/MacOS, which is exactly where the UI
# looks for its helper processes when NYADESK_BIN_DIR is unset.
#
# Requires: Xcode command line tools, Go, Rust, CMake 3.24+, Ninja, and Qt 6
# (brew install qtbase qtsvg qttools ninja cmake).
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

if [[ $(uname -s) != Darwin ]]; then
  echo "[dist-macos] this script must run on macOS" >&2
  exit 1
fi

version=$(sed -n 's/^project(NyaDesk VERSION \([0-9.]*\).*/\1/p' CMakeLists.txt | head -1)
[[ -n $version ]] || { echo "[dist-macos] cannot read the version from CMakeLists.txt" >&2; exit 1; }

arch=$(uname -m)
build_dir=${BUILD_DIR:-build-unix}
bundle="dist/NyaDesk.app"
stage="dist/.macos-stage"

echo "[dist-macos] NyaDesk $version ($arch)"

rm -rf "$bundle" "$stage"
mkdir -p "$build_dir"

# ---- compile ----------------------------------------------------------------
(cd net && go build -trimpath -ldflags "-s -w" -o "../$build_dir/nyadesk-net" ./cmd/nyadesk-net)
cargo build --locked --release -p nyadesk-host --target-dir "$build_dir/cargo"

# Qt comes from Homebrew on a supported host, or from any Qt kit named through
# QT_PREFIX (aqtinstall, the online installer, a framework build). The kit prefix
# is also the only reliable way to find macdeployqt afterwards.
qt_prefix=${QT_PREFIX:-$(brew --prefix qtbase 2>/dev/null || true)}
qt_svg=${QT_SVG_PREFIX:-$(brew --prefix qtsvg 2>/dev/null || true)}
qt_tools=${QT_TOOLS_PREFIX:-$(brew --prefix qttools 2>/dev/null || true)}
if [[ -n $qt_prefix ]]; then
  export CMAKE_PREFIX_PATH="$qt_prefix${CMAKE_PREFIX_PATH:+:$CMAKE_PREFIX_PATH}"
  export QT_ADDITIONAL_PACKAGES_PREFIX_PATH="$qt_svg:$qt_tools"
elif [[ -n ${CMAKE_PREFIX_PATH:-} ]]; then
  qt_prefix=${CMAKE_PREFIX_PATH%%:*}
fi

cmake -S . -B "$build_dir" -G Ninja -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=ON \
  -DNYADESK_NET_EXECUTABLE="$root/$build_dir/nyadesk-net"
cmake --build "$build_dir" --parallel "${CMAKE_BUILD_PARALLEL_LEVEL:-3}"
ctest --test-dir "$build_dir" --output-on-failure

# ---- assemble the bundle ----------------------------------------------------
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
install -m 0755 "$build_dir/ui/nyadesk"        "$bundle/Contents/MacOS/nyadesk"
install -m 0755 "$build_dir/nyadesk-net"       "$bundle/Contents/MacOS/nyadesk-net"
install -m 0755 "$build_dir/cargo/release/nyadesk-host" "$bundle/Contents/MacOS/nyadesk-host"
install -m 0755 "$build_dir/cargo/release/libnyadesk_core.dylib" "$bundle/Contents/MacOS/libnyadesk_core.dylib"
cp -R "$build_dir/ui/fonts" "$bundle/Contents/MacOS/fonts"

cat >"$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>NyaDesk</string>
    <key>CFBundleDisplayName</key><string>NyaDesk</string>
    <key>CFBundleIdentifier</key><string>org.nyadesk.desktop</string>
    <key>CFBundleExecutable</key><string>nyadesk</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${version}</string>
    <key>CFBundleVersion</key><string>${version}</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
</dict>
</plist>
PLIST

# The Rust dylib is referenced as @rpath/libnyadesk_core.dylib; the bundle puts
# it next to the executable, so add that rpath before deploying Qt.
install_name_tool -add_rpath @executable_path "$bundle/Contents/MacOS/nyadesk" 2>/dev/null || true
install_name_tool -add_rpath @executable_path "$bundle/Contents/MacOS/nyadesk-host" 2>/dev/null || true

deployqt=$(command -v macdeployqt || true)
if [[ -z $deployqt && -n $qt_prefix ]]; then
  [[ -x "$qt_prefix/bin/macdeployqt" ]] && deployqt="$qt_prefix/bin/macdeployqt"
fi
if [[ -n $deployqt ]]; then
  "$deployqt" "$bundle" -always-overwrite -verbose=1
else
  # Shipping a bundle that still links the build host's Qt kit would run only on
  # a machine with the same Qt installed, so fail instead of silently producing a
  # non-relocatable package.
  echo "[dist-macos] macdeployqt not found; set QT_PREFIX to a Qt kit that has it" >&2
  exit 1
fi

# ---- sign -------------------------------------------------------------------
# Ad-hoc is the only option without a Developer ID, and Apple silicon refuses to
# run an unsigned arm64 binary at all, so sign every nested Mach-O first and the
# bundle last.
if command -v codesign >/dev/null; then
  find "$bundle/Contents" \( -name '*.dylib' -o -name '*.so' \) -print0 2>/dev/null |
    xargs -0 -I{} codesign --force --sign - --timestamp=none {} 2>/dev/null || true
  if [[ -d $bundle/Contents/Frameworks ]]; then
    find "$bundle/Contents/Frameworks" -maxdepth 2 -name '*.framework' -print0 2>/dev/null |
      xargs -0 -I{} codesign --force --sign - --timestamp=none {} 2>/dev/null || true
  fi
  for helper in nyadesk-net nyadesk-host; do
    codesign --force --sign - --timestamp=none "$bundle/Contents/MacOS/$helper" 2>/dev/null || true
  done
  codesign --force --sign - --timestamp=none "$bundle" 2>/dev/null || true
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
ditto -c -k --sequesterRsrc --keepParent "$bundle" "$zip"
rm -rf "$stage"

echo "[dist-macos] $dmg"
echo "[dist-macos] $zip"
ls -lh "$dmg" "$zip"
