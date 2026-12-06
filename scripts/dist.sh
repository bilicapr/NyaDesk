#!/usr/bin/env bash
# Assemble a Windows distribution folder and zip it.
# Expects: target/debug/{nyadesk-net,nyadesk-host}.exe,
#          build/ui/<CONFIG>/nyadesk.exe with Qt runtime deployed by windeployqt.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
CONFIG=${CONFIG:-Debug}
SRC_UI="build/ui/$CONFIG"
OUT="dist/NyaDesk"
ZIP="dist/NyaDesk-win64.zip"

for f in target/debug/nyadesk-net.exe target/debug/nyadesk-host.exe \
         "$SRC_UI/nyadesk.exe" "$SRC_UI/nyadesk_core.dll"; do
  [ -f "$f" ] || { echo "[dist] missing $f" >&2; exit 1; }
done

rm -rf "$OUT" "$ZIP"
mkdir -p "$OUT/docs"

cp target/debug/nyadesk-net.exe target/debug/nyadesk-host.exe "$OUT/"
cp "$SRC_UI/nyadesk.exe" "$SRC_UI/nyadesk_core.dll" "$OUT/"

# Qt runtime: windeployqt puts DLLs next to the exe and plugins in subdirs.
find "$SRC_UI" -maxdepth 1 -name '*.dll' -exec cp {} "$OUT/" \;
for d in platforms styles tls imageformats iconengines networkinformation generic; do
  [ -d "$SRC_UI/$d" ] && cp -r "$SRC_UI/$d" "$OUT/"
done

cp README.md "$OUT/"
cp docs/*.md "$OUT/docs/"

cat > "$OUT/使用说明.txt" <<'EOF'
NyaDesk 0.1.0（Windows x64）

组件：
  nyadesk-net.exe   网络守护进程（P2P 打洞 + QUIC），每个图形会话运行一个
  nyadesk-host.exe  被控端（采集/编码/输入注入）
  nyadesk.exe       主控端界面

快速开始（两台机器或本机双实例）：
  被控端：
    nyadesk-net.exe --profile default
    nyadesk-host.exe --auto-accept --mode control
  主控端：
    nyadesk-net.exe --profile default
    nyadesk.exe
    在界面中填入被控端显示的 9 位设备 ID（或 6 位配对码）连接。

说明：
  - 默认信令服务器为 http://127.0.0.1:8787（本地开发）；生产环境请在
    nyadesk 的“设置 → 连接设置”里改成 https:// 地址。
  - 首次运行时 Windows 防火墙可能弹窗，请允许 nyadesk-net.exe 的 UDP 入站。
  - 视频与键鼠始终端到端加密（QUIC + 自签证书指纹绑定）。
EOF

powershell -NoProfile -Command "Compress-Archive -Path '$(cygpath -w "$OUT")' -DestinationPath '$(cygpath -w "$ZIP")' -Force" >/dev/null
echo "[dist] $ZIP"
du -h "$ZIP" 2>/dev/null || ls -la "$ZIP"
