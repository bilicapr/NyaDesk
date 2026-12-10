#!/usr/bin/env bash
# Build a Windows installer with Inno Setup 6.3+ or a Linux installer with QtIFW.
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

VERSION=$(sed -n 's/^project(NyaDesk VERSION \([0-9.]*\) .*/\1/p' CMakeLists.txt)
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "[installer] invalid NyaDesk version in CMakeLists.txt" >&2
  exit 1
fi

find_iscc() {
  if [[ -n ${ISCC:-} ]]; then
    command -v "$(cygpath -u "$ISCC")"
    return
  fi
  command -v ISCC.exe && return
  local folder candidate
  for folder in "$(printenv 'ProgramFiles(x86)' || true)" "${ProgramFiles:-}"; do
    [[ -n "$folder" ]] || continue
    candidate="$(cygpath -u "$folder")/Inno Setup 6/ISCC.exe"
    if [[ -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return
    fi
  done
  return 1
}

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    if ! compiler=$(find_iscc); then
      echo "[installer] Inno Setup 6 compiler (ISCC.exe) not found; set ISCC to its path" >&2
      exit 1
    fi
    MSYS2_ARG_CONV_EXCL='*' "$compiler" \
      "/DAppVersion=$VERSION" "/DPayloadDir=$(cygpath -aw dist/NyaDesk)" \
      "/DSetupIcon=$(cygpath -aw ui/assets/nyadesk.ico)" "/O$(cygpath -aw dist)" \
      "$(cygpath -aw scripts/installer/inno/nyadesk.iss)"
    exit
    ;;
esac

# Linux keeps the existing Qt Installer Framework installer.
binarycreator=${BINARYCREATOR:-binarycreator}
if ! command -v "$binarycreator" >/dev/null; then
  echo "[installer] QtIFW binarycreator not found; set BINARYCREATOR to its path" >&2
  exit 1
fi
DATE=$(date +%Y-%m-%d)
mkdir -p build
STAGE=$(mktemp -d "$ROOT/build/qifw.XXXXXXXX")
trap 'rm -rf -- "$STAGE"' EXIT
mkdir -p "$STAGE/config" "$STAGE/packages/org.nyadesk.app/meta" \
  "$STAGE/packages/org.nyadesk.app/data"

sed -e "s|@VERSION@|$VERSION|g" -e "s|@RUNPROGRAM@|@TargetDir@/nyadesk|g" \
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

OUT="$ROOT/dist/NyaDesk-Setup-$VERSION.run"
echo "[installer] compiling $OUT"
"$binarycreator" --offline-only -v \
  -c "$STAGE/config/config.xml" -p "$STAGE/packages" -f "$OUT"
echo "[installer] done"
ls -la "$OUT"
