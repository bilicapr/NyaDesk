#!/usr/bin/env bash
# Build the Debian package from a Flutter Linux bundle.
#
# Layout: the Flutter executable, its lib/ and data/ directories, the Go daemon,
# the Rust host and the Rust core all live in /usr/lib/nyadesk so the loader can
# resolve $ORIGIN/lib; /usr/bin/nyadesk is a symlink into that directory.
set -euo pipefail

if [[ $(uname -s) != Linux ]]; then
  echo "[dist-linux] this script must run on Linux" >&2
  exit 1
fi

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

version=$(tr -d '[:space:]' < VERSION)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "[dist-linux] invalid version in VERSION" >&2
  exit 1
}

work=${BUILD_DIR:-$root/build-linux-flutter}
rm -rf "$work"
mkdir -p "$work" dist
work=$(cd "$work" && pwd)

echo "[dist-linux] NyaDesk $version"

# ---- compile ----------------------------------------------------------------
(cd ../network && go build -trimpath -ldflags "-s -w" -o "$work/nyadesk-net" ./cmd/nyadesk-net)
cargo build --locked --release -p nyadesk-core -p nyadesk-host --manifest-path ../core/Cargo.toml --target-dir "$work/cargo"

flutter=${FLUTTER:-flutter}
# The window layer is the Rust shell, not Flutter's C++ runner, so it must exist
# before `flutter build linux` runs its install step.
cargo build --locked --release --manifest-path shell/Cargo.toml
# A WSL Flutter whose SDK pins older transitive packages rewrites
# pubspec.lock during resolution. The lock belongs to the repository, not to
# this build tree, so restore it once the Linux bundle is out: otherwise a
# Linux packaging run silently downgrades dependencies the other platforms ship.
lock=../nyadesk_ui/pubspec.lock
lock_backup=$(mktemp)
cp "$lock" "$lock_backup"
(cd ../nyadesk_ui && "$flutter" build linux --release) || {
  cp "$lock_backup" "$lock"
  rm -f "$lock_backup"
  echo "[dist-linux] flutter build linux failed" >&2
  exit 1
}
if ! cmp -s "$lock_backup" "$lock"; then
  echo "[dist-linux] restoring pubspec.lock (the Linux SDK re-resolved it)" >&2
  cp "$lock_backup" "$lock"
fi
rm -f "$lock_backup"

bundle=../nyadesk_ui/build/linux/x64/release/bundle
[[ -x $bundle/nyadesk ]] || {
  echo "[dist-linux] flutter did not produce $bundle/nyadesk" >&2
  exit 1
}

# ---- stage ------------------------------------------------------------------
pkg=$work/pkg
rm -rf "$pkg"
mkdir -p "$pkg/usr/lib/nyadesk/bin" "$pkg/usr/lib/nyadesk/lib" \
  "$pkg/usr/bin" "$pkg/usr/share/applications" \
  "$pkg/usr/share/icons/hicolor/512x512/apps" "$pkg/usr/share/doc/nyadesk" "$pkg/DEBIAN"

cp -R "$bundle/." "$pkg/usr/lib/nyadesk/"
install -m 0755 "$work/nyadesk-net" "$pkg/usr/lib/nyadesk/bin/"
install -m 0755 "$work/cargo/release/nyadesk-host" "$pkg/usr/lib/nyadesk/bin/"
install -m 0755 "$work/cargo/release/libnyadesk_core.so" "$pkg/usr/lib/nyadesk/"
ln -sf ../lib/nyadesk/nyadesk "$pkg/usr/bin/nyadesk"
install -m 0644 scripts/installer/deb/nyadesk.desktop "$pkg/usr/share/applications/"
install -m 0644 branding/nyadesk.png "$pkg/usr/share/icons/hicolor/512x512/apps/"
install -m 0644 ../../LICENSE "$pkg/usr/share/doc/nyadesk/copyright"

# ---- dependencies -----------------------------------------------------------
shlibs=$work/shlibs
rm -rf "$shlibs"
mkdir -p "$shlibs/debian"
cat >"$shlibs/debian/control" <<'CONTROL'
Source: nyadesk
Section: net
Priority: optional
Maintainer: NyaDesk <mc2726944878@gmail.com>
Standards-Version: 4.6.2

Package: nyadesk
Architecture: any
CONTROL

depends=""
if command -v dpkg-shlibdeps >/dev/null; then
  targets=("$pkg/usr/lib/nyadesk/nyadesk" "$pkg/usr/lib/nyadesk/bin/nyadesk-host" "$pkg/usr/lib/nyadesk/bin/nyadesk-net")
  while IFS= read -r lib; do targets+=("$lib"); done \
    < <(find "$pkg/usr/lib/nyadesk" -maxdepth 2 -name '*.so*' -type f)
  (cd "$shlibs" && dpkg-shlibdeps -O "${targets[@]}" 2>/dev/null || true) \
    | sed -n 's/^shlibs:Depends=//p' >"$shlibs/depends.txt"
  depends=$(tr -d '\n' <"$shlibs/depends.txt")
fi
[[ -n $depends ]] || depends="libgtk-3-0, libglib2.0-0, libblkid1, liblzma5, libstdc++6"

size_kb=$(du -sk "$pkg/usr" | cut -f1)
cat >"$pkg/DEBIAN/control" <<CONTROL
Package: nyadesk
Version: $version
Architecture: amd64
Maintainer: NyaDesk <mc2726944878@gmail.com>
Installed-Size: $size_kb
Depends: $depends
Recommends: pipewire, xdg-desktop-portal
Section: net
Priority: optional
Homepage: https://github.com/bilicapr/NyaDesk
Description: Remote desktop and remote assistance client
 NyaDesk connects to another desktop or phone, streams the screen and forwards
 keyboard and mouse input over QUIC, falling back to a relay when a direct path
 is not available.
CONTROL

# ---- package ----------------------------------------------------------------
find "$pkg" -type d -exec chmod 0755 {} +
find "$pkg" -type f -exec chmod 0644 {} +
find "$pkg/usr/lib/nyadesk" -type f -name '*.so*' -exec chmod 0755 {} +
find "$pkg/usr/lib/nyadesk/bin" -type f -exec chmod 0755 {} +
chmod 0755 "$pkg/usr/lib/nyadesk/nyadesk"

deb="dist/nyadesk_${version}_amd64.deb"
rm -f "$deb"
dpkg-deb --build --root-owner-group "$pkg" "$deb"

# A DrvFs/NTFS build tree (WSL /mnt/e) ignores chmod and records every file as
# 0777; repack on the recorded modes when that happened.
stage=$(mktemp -d /tmp/nyadesk-deb.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
dpkg-deb -R "$deb" "$stage/pkg"
if find "$stage/pkg" -type f -perm -0002 | grep -q .; then
  find "$stage/pkg" -type d -exec chmod 0755 {} +
  find "$stage/pkg" -type f -exec chmod 0644 {} +
  find "$stage/pkg/usr/lib/nyadesk" -type f -name '*.so*' -exec chmod 0755 {} +
  find "$stage/pkg/usr/lib/nyadesk/bin" -type f -exec chmod 0755 {} +
  chmod 0755 "$stage/pkg/usr/lib/nyadesk/nyadesk"
  echo "[dist-linux] normalising recorded file modes" >&2
  rm -f "$deb"
  dpkg-deb --build --root-owner-group "$stage/pkg" "$deb"
fi

echo "[dist-linux] $deb"
dpkg-deb -f "$deb" Version Depends
