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

(cd net && go build -trimpath -o "$build_dir/nyadesk-net" ./cmd/nyadesk-net)
cargo build --locked --release -p nyadesk-host --target-dir "$build_dir/cargo"
cmake -S . -B "$build_dir" -G Ninja -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=ON \
  -DNYADESK_PACKAGE_DEB=ON -DNYADESK_NET_EXECUTABLE="$build_dir/nyadesk-net"
cmake --build "$build_dir" --parallel "${CMAKE_BUILD_PARALLEL_LEVEL:-3}"
ctest --test-dir "$build_dir" --output-on-failure
cpack --config "$build_dir/CPackConfig.cmake" -B "$root/dist"
