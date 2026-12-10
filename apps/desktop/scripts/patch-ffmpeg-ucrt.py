#!/usr/bin/env python3
"""Point FFmpeg DLL CRT imports away from the api-ms-win-crt-* API sets.

Some Windows images (LTSC / IoT) ship without the UCRT API-set mapping, and
then avcodec/swresample fail to load with "api-ms-win-crt-locale ... not found".
Every api-ms-win-crt-* name forwards 1:1 into ucrtbase.dll, so we rewrite the
import names in place (a shorter name plus NUL is safe: the loader stops at the
first NUL and the leftover tail belongs to the original string).

Usage: python scripts/patch-ffmpeg-ucrt.py <ffmpeg-bin-dir> [--copy-to DIR]
Idempotent. With --copy-to, the patched DLLs are copied to DIR.
"""

import re
import shutil
import sys
from pathlib import Path

CRT_RE = re.compile(rb"api-ms-win-crt-[a-z0-9-]+\.dll")
EXTRA = {
    b"api-ms-win-core-synch-l1-2-0.dll": b"KERNELBASE.dll\x00",
    b"api-ms-win-core-winrt-l1-1-0.dll": b"combase.dll\x00",
}

LIBRARIES = [
    "avcodec-63.dll",
    "avutil-61.dll",
    "swresample-7.dll",
    "swscale-10.dll",
    "avformat-63.dll",
    "avfilter-12.dll",
    "avdevice-63.dll",
]


def patch(path: Path) -> int:
    data = bytearray(path.read_bytes())
    changed = 0
    for match in CRT_RE.finditer(bytes(data)):
        data[match.start():match.start() + len(b"ucrtbase.dll\x00")] = b"ucrtbase.dll\x00"
        changed += 1
    for name, replacement in EXTRA.items():
        start = 0
        while True:
            index = bytes(data).find(name, start)
            if index < 0:
                break
            data[index:index + len(replacement)] = replacement
            start = index + len(replacement)
            changed += 1
    if changed:
        path.write_bytes(data)
    return changed


def main() -> int:
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    source = Path(sys.argv[1])
    copy_to = None
    if "--copy-to" in sys.argv:
        copy_to = Path(sys.argv[sys.argv.index("--copy-to") + 1])
    copied = 0
    for name in LIBRARIES:
        dll = source / name
        if not dll.exists():
            continue
        count = patch(dll)
        print(f"{name}: patched {count} import name(s)")
        if copy_to:
            copy_to.mkdir(parents=True, exist_ok=True)
            shutil.copy2(dll, copy_to / name)
            copied += 1
    if copy_to:
        print(f"copied {copied} DLL(s) to {copy_to}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
