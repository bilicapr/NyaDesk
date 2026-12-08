#!/usr/bin/env bash
# Build the desktop Go C ABI for iOS without an app target or signing identity.
set -euo pipefail

fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }
[[ $(uname -s) == Darwin ]] || fail 'iOS builds require macOS with Xcode.'
for cmd in go xcrun xcodebuild; do
    command -v "$cmd" >/dev/null || fail "Missing $cmd; install the Go toolchain and select a full Xcode installation."
done

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
net_dir=${GO_NET_DIR:-"$repo/../NyaDesk/net"}
[[ -f "$net_dir/go.mod" ]] || fail 'Clone NyaDesk next to this repository or set GO_NET_DIR to NyaDesk/net.'
net_dir=$(cd -- "$net_dir" && pwd -P)
min_ios=${IOS_MIN_VERSION:-16.0}
[[ $min_ios =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || fail 'IOS_MIN_VERSION must be a version such as 16.0.'

out_dir="$repo/dist/ios"
out="$out_dir/NyaDeskNet.xcframework"
[[ ! -e "$out" && ! -L "$out" ]] || fail "Move the previous build out of $out before rebuilding."
mkdir -p -- "$out_dir"
stage=$(mktemp -d "$out_dir/.nyadesk-ios.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT

mkdir "$stage/headers"
# Keep one canonical public C interface for both JNI and Swift.
cp "$repo/app/src/main/cpp/include/nyadesk_net.h" "$repo/ios/interop/module.modulemap" "$stage/headers/"
cat > "$stage/clang-ios" <<'CC_WRAPPER'
#!/bin/bash
exec xcrun --sdk "$NYA_IOS_SDK" clang -target "$NYA_IOS_TARGET" -isysroot "$NYA_IOS_SYSROOT" "$@"
CC_WRAPPER
chmod +x "$stage/clang-ios"

for sdk in iphoneos iphonesimulator; do
    target="arm64-apple-ios$min_ios"
    if [[ $sdk == iphonesimulator ]]; then target="$target-simulator"; fi
    sysroot=$(xcrun --sdk "$sdk" --show-sdk-path)
    slice="$stage/$sdk"
    mkdir "$slice"
    archive="$slice/libnyadesk_net.a"

    printf 'Building Go engine for %s (%s)\n' "$sdk" "$target"
    env GOOS=ios GOARCH=arm64 CGO_ENABLED=1 GOWORK=off DARWIN_SDK="$sdk" \
        CC="\"$stage/clang-ios\"" NYA_IOS_SDK="$sdk" NYA_IOS_TARGET="$target" NYA_IOS_SYSROOT="$sysroot" \
        CGO_LDFLAGS='-framework CoreFoundation -framework Security' \
        go -C "$net_dir" build -mod=readonly -trimpath -buildmode=c-archive -o "$archive" ./mobile/capi

    # This tests the actual Swift import and link, not just the archive format.
    xcrun --sdk "$sdk" swiftc -target "$target" -sdk "$sysroot" -I "$stage/headers" \
        "$repo/ios/smoke/BridgeSmoke.swift" "$archive" \
        -framework CoreFoundation -framework Security -lresolv -o "$slice/bridge-smoke"
    printf 'Swift bridge linked for %s\n' "$sdk"
done

xcodebuild -create-xcframework \
    -library "$stage/iphoneos/libnyadesk_net.a" -headers "$stage/headers" \
    -library "$stage/iphonesimulator/libnyadesk_net.a" -headers "$stage/headers" \
    -output "$stage/NyaDeskNet.xcframework"
mv "$stage/NyaDeskNet.xcframework" "$out"
printf 'Unsigned iOS library: %s\n' "$out"
