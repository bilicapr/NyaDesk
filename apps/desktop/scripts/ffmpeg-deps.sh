#!/usr/bin/env bash
# Stage the FFmpeg runtime DLLs next to the development executables.
#
# The DLLs are patched so their CRT imports point at ucrtbase.dll instead of
# the api-ms-win-crt-* API sets, which some Windows images (LTSC/IoT) do not
# map. The patch is harmless on images where the API sets do exist.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
KIT=${FFMPEG_DIR:-$(cygpath -u "${LOCALAPPDATA:-$HOME/AppData/Local}")/Programs/NyaDeskTools/ffmpeg}
PY=${NYADESK_PYTHON:-$(cygpath -u "${LOCALAPPDATA:-$HOME/AppData/Local}")/Programs/NyaDeskTools/python/python.exe}

[ -d "$KIT/bin" ] || {
  echo "[ffmpeg-deps] FFmpeg dev kit not found at $KIT" >&2
  exit 1
}

stage() {
  local dir=$1
  [ -d "$dir" ] || return 0
  if [ -x "$PY" ]; then
    "$PY" "$ROOT/scripts/patch-ffmpeg-ucrt.py" "$(cygpath -w "$KIT/bin")" \
      --copy-to "$(cygpath -w "$dir")" >/dev/null
  else
    cp "$KIT"/bin/avcodec-*.dll "$KIT"/bin/avutil-*.dll \
       "$KIT"/bin/swresample-*.dll "$KIT"/bin/swscale-*.dll "$dir"/ 2>/dev/null || true
  fi
  echo "[ffmpeg-deps] staged into $dir"
}

stage "$ROOT/target/debug"
stage "$ROOT/build/ui/Debug"
stage "$ROOT/build/ui/Release"
