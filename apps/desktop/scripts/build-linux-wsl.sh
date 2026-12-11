#!/usr/bin/env bash
# Build the Ubuntu 24.04 x64 .deb from inside WSL. Called by release-all.ps1.
#
#   bash build-linux-wsl.sh <repo-posix-path> [version]
#
# The build tree lives on the ext4 side (/tmp) because a DrvFs tree under /mnt/*
# is several times slower and loses file modes; dist-linux.sh already normalises
# the recorded modes when the deb is assembled from an NTFS checkout.
set -euo pipefail

repo=${1:?usage: build-linux-wsl.sh <repo-posix-path> [version]}
version=${2:-}
cd "$repo"

echo "[linux] $(. /etc/os-release && echo "$PRETTY_NAME") / $(uname -m)"

need=()
for tool in cmake ninja g++ pkg-config dpkg-deb dpkg-shlibdeps file go cargo; do
  command -v "$tool" >/dev/null || need+=("$tool")
done
for mod in Qt6Widgets Qt6Network; do
  pkg-config --exists "$mod" 2>/dev/null || need+=("$mod")
done

if ((${#need[@]})); then
  echo "[linux] missing: ${need[*]}"
  pkgs=()
  for p in "${need[@]}"; do
    case "$p" in
      cmake) pkgs+=(cmake) ;;
      ninja) pkgs+=(ninja-build) ;;
      g++) pkgs+=(g++) ;;
      pkg-config) pkgs+=(pkg-config) ;;
      dpkg-deb|dpkg-shlibdeps) pkgs+=(dpkg-dev) ;;
      file) pkgs+=(file) ;;
      Qt6Widgets) pkgs+=(qt6-base-dev libqt6svg6-dev) ;;
      Qt6Network) pkgs+=(qt6-base-dev) ;;
      go) echo "[linux] install Go inside WSL first (tools/go/bin on PATH)" >&2; exit 1 ;;
      cargo) echo "[linux] install Rust inside WSL first (~/.cargo/bin on PATH)" >&2; exit 1 ;;
    esac
  done
  if ((${#pkgs[@]})); then
    mapfile -t pkgs < <(printf '%s\n' "${pkgs[@]}" | sort -u)
    echo "[linux] apt-get install ${pkgs[*]}"
    sudo_cmd=()
    [[ $(id -u) -ne 0 ]] && sudo_cmd=(sudo -n)
    "${sudo_cmd[@]}" apt-get update -qq
    DEBIAN_FRONTEND=noninteractive "${sudo_cmd[@]}" apt-get install -y -qq "${pkgs[@]}"
  fi
fi

build_dir=${BUILD_DIR:-/tmp/nyadesk-build-linux}
rm -rf "$build_dir"
mkdir -p "$build_dir"

echo "[linux] building in $build_dir"
BUILD_DIR="$build_dir" CMAKE_BUILD_PARALLEL_LEVEL="${CMAKE_BUILD_PARALLEL_LEVEL:-$(nproc)}" \
  bash apps/desktop/scripts/dist-linux.sh

deb=$(ls -t "$repo"/apps/desktop/dist/nyadesk_*_amd64.deb | head -1)
got=$(dpkg-deb -f "$deb" Version)
arch=$(dpkg-deb -f "$deb" Architecture)
echo "[linux] $(basename "$deb") version=$got arch=$arch"
if [[ -n $version && $got != "$version" ]]; then
  echo "[linux] version mismatch: expected $version, the package says $got" >&2
  exit 1
fi
rm -rf "$build_dir"
echo "[linux] ok"
