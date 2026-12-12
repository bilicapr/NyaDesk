#!/usr/bin/env bash
# Build the Windows installer. Linux and macOS packages come from
# scripts/dist-linux.sh and scripts/dist-macos.sh, which drive Flutter directly.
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

VERSION=$(tr -d '[:space:]' < VERSION)
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "[installer] invalid NyaDesk version in VERSION" >&2
  exit 1
fi

find_iscc() {
  if [[ -n ${ISCC:-} ]]; then
    cygpath -u "$ISCC"
    return
  fi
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
  MINGW*|MSYS*|CYGWIN*) ;;
  *)
    echo "[installer] the Inno Setup build only runs on Windows; use scripts/dist-linux.sh for the .deb" >&2
    exit 1
    ;;
esac

if ! compiler=$(find_iscc); then
  echo "[installer] Inno Setup 6 compiler (ISCC.exe) not found; set ISCC to its path" >&2
  exit 1
fi

MSYS2_ARG_CONV_EXCL='*' "$compiler" \
  "/DAppVersion=$VERSION" "/DPayloadDir=$(cygpath -aw dist/NyaDesk)" \
  "/DSetupIcon=$(cygpath -aw branding/nyadesk.ico)" "/O$(cygpath -aw dist)" \
  "$(cygpath -aw scripts/installer/inno/nyadesk.iss)"
echo "[installer] dist/NyaDesk-Setup-$VERSION.exe"
