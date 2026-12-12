#!/usr/bin/env bash
# Assemble a Windows distribution folder and zip it.
# Layout: the Flutter shell (nyadesk.exe, flutter_windows.dll, data\) lives at
# the root; the helper executables ship under bin\ next to it.
# Expects: ../core/target/<debug|release>/{nyadesk-net,nyadesk-host}.exe and a
#          finished `flutter build windows` in flutter/build/windows/x64/runner/
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
CONFIG=${CONFIG:-Debug}
if [ "$CONFIG" = "Release" ]; then
  CARGO_OUT="../core/target/release"
else
  CARGO_OUT="../core/target/debug"
fi
SRC_UI="flutter/build/windows/x64/runner/$CONFIG"
OUT="dist/NyaDesk"
VERSION=$(sed -n 's/^project(NyaDesk VERSION \([0-9.]*\).*/\1/p' CMakeLists.txt | head -1)
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "[dist] invalid NyaDesk version in CMakeLists.txt" >&2
  exit 1
fi
ZIP="dist/NyaDesk-win64-$VERSION.zip"

for f in "$CARGO_OUT/nyadesk-net.exe" "$CARGO_OUT/nyadesk-host.exe" \
         "$CARGO_OUT/nyadesk_core.dll" \
         "$SRC_UI/nyadesk.exe" "$SRC_UI/flutter_windows.dll"; do
  [ -f "$f" ] || { echo "[dist] missing $f" >&2; exit 1; }
done

rm -rf "$OUT" "$ZIP"
mkdir -p "$OUT/bin"

cp "$CARGO_OUT/nyadesk-net.exe" "$CARGO_OUT/nyadesk-host.exe" "$OUT/bin/"
# The Flutter shell dlopens nyadesk_core.dll for decode; it must sit beside it.
cp "$CARGO_OUT/nyadesk_core.dll" "$OUT/"
cp "$SRC_UI/nyadesk.exe" "$SRC_UI/flutter_windows.dll" "$OUT/"

# Flutter's engine dependencies: the ANGLE/D3D shims and the app-local CRT.
for dll in D3Dcompiler_47.dll dxcompiler.dll; do
  [ -f "$SRC_UI/$dll" ] && cp "$SRC_UI/$dll" "$OUT/"
done
find "$SRC_UI" -maxdepth 1 \( -name 'msvcp140*.dll' -o -name 'vcruntime140*.dll' \
  -o -name 'concrt140.dll' \) -exec cp {} "$OUT/" \;

# The AOT snapshot and Flutter assets.
[ -d "$SRC_UI/data" ] && cp -r "$SRC_UI/data" "$OUT/"

# MSVC runtime: Qt-free builds still link the VC143 CRT for the Rust helpers.
# Machines that never installed the Visual C++ redistributable cannot start
# nyadesk.exe at all, so ship the app-local CRT DLLs next to the exe.
find_msvc_crt() {
  local vswhere vs_path crt
  for vswhere in \
    "/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe" \
    "/c/Program Files/Microsoft Visual Studio/Installer/vswhere.exe"; do
    [ -x "$vswhere" ] || continue
    vs_path=$("$vswhere" -latest -products '*' -property installationPath 2>/dev/null | tr -d '\r\n')
    if [ -n "$vs_path" ]; then
      crt=$(ls -d "$(cygpath -u "$vs_path")"/VC/Redist/MSVC/*/x64/Microsoft.VC*.CRT 2>/dev/null | sort -V | tail -1)
      [ -n "$crt" ] && { echo "$crt"; return 0; }
    fi
  done
  crt=$(ls -d \
    "/c/Program Files/Microsoft Visual Studio/"*/*/VC/Redist/MSVC/*/x64/Microsoft.VC*.CRT \
    "/c/Program Files (x86)/Microsoft Visual Studio/"*/*/VC/Redist/MSVC/*/x64/Microsoft.VC*.CRT \
    2>/dev/null | sort -V | tail -1)
  [ -n "$crt" ] && { echo "$crt"; return 0; }
  return 1
}
CRT_DIR=$(find_msvc_crt || true)
if [ -n "$CRT_DIR" ] && [ -d "$CRT_DIR" ]; then
  cp "$CRT_DIR"/*.dll "$OUT/"
else
  echo "[dist] warning: MSVC runtime DLLs not found; target machines must install the VC++ redistributable" >&2
fi

# FFmpeg runtime (hardware decode). The kit is patched for images without
# the UCRT API-set mapping; see scripts/patch-ffmpeg-ucrt.py.
FFMPEG_KIT=${FFMPEG_DIR:-$(cygpath -u "${LOCALAPPDATA:-$HOME/AppData/Local}")/Programs/NyaDeskTools/ffmpeg}
for lib in avcodec avutil swresample swscale; do
  for dll in "$FFMPEG_KIT"/bin/${lib}-*.dll; do
    [ -f "$dll" ] && cp "$dll" "$OUT/"
  done
done

powershell -NoProfile -Command "Compress-Archive -Path '$(cygpath -w "$OUT")' -DestinationPath '$(cygpath -w "$ZIP")' -Force" >/dev/null
echo "[dist] $ZIP"
du -h "$ZIP" 2>/dev/null || ls -la "$ZIP"
