#!/usr/bin/env bash
# Assemble a Windows distribution folder and zip it.
# Layout: nyadesk.exe and the Qt runtime live at the root (as windeployqt
# expects); the helper executables ship under bin\ next to it.
# Expects: target/debug/{nyadesk-net,nyadesk-host}.exe,
#          build/ui/<CONFIG>/nyadesk.exe with Qt runtime deployed by windeployqt.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
CONFIG=${CONFIG:-Debug}
if [ "$CONFIG" = "Release" ]; then
  CARGO_OUT="target/release"
else
  CARGO_OUT="target/debug"
fi
SRC_UI="build/ui/$CONFIG"
OUT="dist/NyaDesk"
ZIP="dist/NyaDesk-win64.zip"

for f in "$CARGO_OUT/nyadesk-net.exe" "$CARGO_OUT/nyadesk-host.exe" \
         "$SRC_UI/nyadesk.exe" "$SRC_UI/nyadesk_core.dll"; do
  [ -f "$f" ] || { echo "[dist] missing $f" >&2; exit 1; }
done

rm -rf "$OUT" "$ZIP"
mkdir -p "$OUT/docs" "$OUT/bin"

cp "$CARGO_OUT/nyadesk-net.exe" "$CARGO_OUT/nyadesk-host.exe" "$OUT/bin/"
cp "$SRC_UI/nyadesk.exe" "$SRC_UI/nyadesk_core.dll" "$OUT/"

# Qt runtime: windeployqt puts DLLs next to the exe and plugins in subdirs.
find "$SRC_UI" -maxdepth 1 -name '*.dll' -exec cp {} "$OUT/" \;
for d in platforms styles tls imageformats iconengines networkinformation generic fonts; do
  [ -d "$SRC_UI/$d" ] && cp -r "$SRC_UI/$d" "$OUT/"
done

# MSVC runtime: Qt and the Rust binaries link the VC143 CRT. Machines that
# never installed the Visual C++ redistributable cannot start nyadesk.exe at
# all (and then not even a log folder is created), so ship the app-local CRT
# DLLs next to the exe. windeployqt only copies them from a VS developer shell.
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
  # Fallback for machines without vswhere: scan the usual install roots.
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

cp README.md "$OUT/"
cp docs/*.md "$OUT/docs/"

VERSION=$(sed -n 's/^project(NyaDesk VERSION \([0-9.]*\).*/\1/p' CMakeLists.txt | head -1)
VERSION=${VERSION:-0.0.0}

cat > "$OUT/使用说明.txt" <<EOF
NyaDesk ${VERSION}（Windows x64）

组件：
  nyadesk.exe        主控端界面（启动时会自动拉起 bin 下的守护进程）
  bin\nyadesk-net.exe   网络守护进程（P2P 打洞 + QUIC）
  bin\nyadesk-host.exe  被控端（采集/编码/输入注入）

快速开始：
  直接双击 nyadesk.exe。它会自动启动本机服务并生成配对码；
  在被控端界面打开「允许他人远程协助」，把 9 位设备 ID 或 6 位配对码发给对方，
  控制端填入后点「连接」即可。

说明：
  - 默认信令服务器为 http://127.0.0.1:8787（本地开发）；生产环境请在
    nyadesk 的“设置 → 连接设置”里改成 https:// 地址。
  - 首次运行时 Windows 防火墙可能弹窗，请允许 bin\nyadesk-net.exe 的 UDP 入站。
  - 视频与键鼠始终端到端加密（QUIC + 自签证书指纹绑定）。
EOF

powershell -NoProfile -Command "Compress-Archive -Path '$(cygpath -w "$OUT")' -DestinationPath '$(cygpath -w "$ZIP")' -Force" >/dev/null
echo "[dist] $ZIP"
du -h "$ZIP" 2>/dev/null || ls -la "$ZIP"
