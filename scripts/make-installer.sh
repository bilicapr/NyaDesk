#!/usr/bin/env bash
# Build the NyaDesk installer with Qt Installer Framework.
# The same layout and script run on Linux (binarycreator from the Linux QtIFW
# build) to produce a Linux installer; only the payload directory differs.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

[ -d dist/NyaDesk ] || {
  echo "[installer] dist/NyaDesk missing; run scripts/dist.sh first" >&2
  exit 1
}

# The installer bundles the same runtime-only tree as the portable ZIP.
# Refuse a staging directory produced by an older packager instead of shipping its docs.
for entry in docs README.md '使用说明.txt'; do
  if [[ -e "dist/NyaDesk/$entry" || -L "dist/NyaDesk/$entry" ]]; then
    echo "[installer] stale dist/NyaDesk payload contains $entry; rebuild it with scripts/dist.sh" >&2
    exit 1
  fi
done

VERSION=$(sed -n 's/^project(NyaDesk VERSION \([0-9.]*\).*/\1/p' CMakeLists.txt | head -1)
VERSION=${VERSION:-0.0.0}
DATE=$(date +%Y-%m-%d)

# --- locate binarycreator -------------------------------------------------
# Prefer the newest QtIFW; 4.8.1+ ships the Simplified Chinese translations
# that 4.7 lacks, so an older install only yields an English wizard.
find_binarycreator() {
  local root candidate
  for root in \
    "${QTDIR:-}/../Tools/QtInstallerFramework" \
    "$LOCALAPPDATA/Qt/Tools/QtInstallerFramework" \
    "$HOME/Qt/Tools/QtInstallerFramework"; do
    [ -d "$root" ] || continue
    candidate=$(ls -d "$root"/*/bin/binarycreator* 2>/dev/null | sort -V | tail -1)
    [ -n "$candidate" ] && [ -x "$candidate" ] && { echo "$candidate"; return 0; }
  done
  return 1
}

if ! BINARYCREATOR=$(find_binarycreator); then
  echo "[installer] Qt Installer Framework not found; installing via aqt" >&2
  PYDIR="${LOCALAPPDATA:-$HOME}/Programs/NyaDeskTools/python"
  if [ -x "$PYDIR/Scripts/aqt.exe" ]; then
    "$PYDIR/Scripts/aqt.exe" install-tool windows desktop tools_ifw qt.tools.ifw.47 \
      -O "$(cygpath -w "${LOCALAPPDATA:-$HOME}/Qt")"
  elif command -v aqt >/dev/null; then
    aqt install-tool "$(uname -s | grep -qi mingw && echo windows || echo linux)" desktop \
      tools_ifw -O "$HOME/Qt"
  else
    echo "[installer] aqt not available; install QtIFW manually" >&2
    exit 1
  fi
  BINARYCREATOR=$(find_binarycreator) || {
    echo "[installer] binarycreator still missing after install" >&2
    exit 1
  }
fi

# --- stage the installer tree --------------------------------------------
STAGE="$ROOT/build/qifw"
rm -rf "$STAGE"
mkdir -p "$STAGE/config" "$STAGE/packages/org.nyadesk.app/meta" \
  "$STAGE/packages/org.nyadesk.app/data"

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) RUNPROGRAM="@TargetDir@/nyadesk.exe" ;;
  *) RUNPROGRAM="@TargetDir@/nyadesk" ;;
esac
if [ -f dist/NyaDesk/nyadesk.exe ]; then
  RUNPROGRAM="@TargetDir@/nyadesk.exe"
fi

sed -e "s|@VERSION@|$VERSION|g" -e "s|@RUNPROGRAM@|$RUNPROGRAM|g" \
  scripts/installer/qifw/config/config.xml > "$STAGE/config/config.xml"
sed -e "s|@VERSION@|$VERSION|g" -e "s|@DATE@|$DATE|g" \
  scripts/installer/qifw/packages/org.nyadesk.app/meta/package.xml \
  > "$STAGE/packages/org.nyadesk.app/meta/package.xml"
cp scripts/installer/qifw/packages/org.nyadesk.app/meta/installscript.qs \
  "$STAGE/packages/org.nyadesk.app/meta/"

cp ui/assets/nyadesk.ico "$STAGE/config/nyadesk.ico"
cp ui/assets/nyadesk.png "$STAGE/config/nyadesk.png"
cp ui/assets/nyadesk-128.png "$STAGE/config/nyadesk-logo.png"

cp -R dist/NyaDesk/. "$STAGE/packages/org.nyadesk.app/data/"

# --- build ----------------------------------------------------------------
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) OUT="$ROOT/dist/NyaDesk-Setup-$VERSION.exe" ;;
  *) OUT="$ROOT/dist/NyaDesk-Setup-$VERSION.run" ;;
esac

echo "[installer] compiling $OUT"
"$BINARYCREATOR" --offline-only -v \
  -c "$STAGE/config/config.xml" -p "$STAGE/packages" -f "$OUT"

echo "[installer] done"
ls -la "$OUT"
