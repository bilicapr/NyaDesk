#!/usr/bin/env bash
# Build a native Debian package using distro-provided runtime libraries.
set -euo pipefail

if [[ $(uname -s) != Linux ]] || ! command -v dpkg-shlibdeps >/dev/null || ! command -v file >/dev/null; then
  echo "[dist] building the .deb requires Linux, dpkg-dev and file" >&2
  exit 1
fi

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
build_dir=${BUILD_DIR:-build-linux}
mkdir -p "$build_dir"
build_dir=$(cd "$build_dir" && pwd)

(cd ../network && go build -trimpath -o "$build_dir/nyadesk-net" ./cmd/nyadesk-net)
cargo build --locked --release -p nyadesk-host --manifest-path ../core/Cargo.toml --target-dir "$build_dir/cargo"
cmake -S . -B "$build_dir" -G Ninja -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=ON \
  -DNYADESK_PACKAGE_DEB=ON -DNYADESK_NET_EXECUTABLE="$build_dir/nyadesk-net"
cmake --build "$build_dir" --parallel "${CMAKE_BUILD_PARALLEL_LEVEL:-3}"
ctest --test-dir "$build_dir" --output-on-failure
cpack --config "$build_dir/CPackConfig.cmake" -B "$root/dist"

# A DrvFs/NTFS build tree (WSL /mnt/c, /mnt/e) ignores chmod and reports every
# file as 0777, and CPack archives those modes, so dpkg would install the
# executables, the .desktop file and the docs world-writable. Repack the archive
# on a POSIX filesystem when the recorded modes are wrong.
deb=$(ls -t "$root/dist"/nyadesk_*_amd64.deb | head -1)
stage=$(mktemp -d /tmp/nyadesk-deb.XXXXXXXX)
trap 'rm -rf "$stage"' EXIT
dpkg-deb -R "$deb" "$stage/pkg"
if find "$stage/pkg" -type f -perm -0002 | grep -q .; then
  find "$stage/pkg" -type d -exec chmod 0755 {} +
  find "$stage/pkg" -type f -exec chmod 0644 {} +
  find "$stage/pkg" -type f \( -name '*.so' -o -name '*.so.*' \) -exec chmod 0755 {} +
  find "$stage/pkg/usr/lib/nyadesk/bin" -type f -exec chmod 0755 {} +
  chmod 0755 "$stage/pkg/usr/lib/nyadesk/nyadesk"
  # Maintainer scripts are executed by dpkg and must stay 0755.
  if [[ -d $stage/pkg/DEBIAN ]]; then
    find "$stage/pkg/DEBIAN" -maxdepth 1 -type f -name 'post*' -exec chmod 0755 {} +
    find "$stage/pkg/DEBIAN" -maxdepth 1 -type f -name 'pre*' -exec chmod 0755 {} +
  fi
  echo "[dist] normalising recorded file modes in $(basename "$deb")" >&2
  rm -f "$deb"
  dpkg-deb --build --root-owner-group "$stage/pkg" "$deb"
fi
echo "[dist] $(basename "$deb")"
