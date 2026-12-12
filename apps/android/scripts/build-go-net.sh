#!/usr/bin/env bash
# Cross-compiles the shared Go network stack (apps/network/mobile/capi) into libnyadesk_net.so for Android ABIs.
#
# Usage:
#   ./scripts/build-go-net.sh
#   ABIS="arm64-v8a" ./scripts/build-go-net.sh
#   ANDROID_NDK_HOME=/path/to/ndk ./scripts/build-go-net.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
GO_NET_DIR="${GO_NET_DIR:-$(cd "${REPO_ROOT}/../network" && pwd)}"
API_LEVEL="${API_LEVEL:-26}"
ABIS="${ABIS:-arm64-v8a armeabi-v7a x86_64}"

if [[ ! -f "${GO_NET_DIR}/go.mod" ]]; then
    echo "ERROR: Go module not found at ${GO_NET_DIR} (set GO_NET_DIR to override)" >&2
    exit 1
fi

resolve_ndk() {
    for var in "${ANDROID_NDK_HOME:-}" "${ANDROID_NDK_ROOT:-}" "${NDK_HOME:-}"; do
        if [[ -n "${var}" && -d "${var}" ]]; then
            echo "${var}"
            return 0
        fi
    done
    local sdk_candidates=()
    [[ -n "${ANDROID_HOME:-}" ]] && sdk_candidates+=("${ANDROID_HOME}")
    [[ -n "${ANDROID_SDK_ROOT:-}" ]] && sdk_candidates+=("${ANDROID_SDK_ROOT}")
    sdk_candidates+=("${HOME}/Android/Sdk" "${HOME}/Library/Android/sdk")
    for sdk in "${sdk_candidates[@]}"; do
        if [[ -d "${sdk}/ndk" ]]; then
            local latest
            latest="$(ls -1 "${sdk}/ndk" | sort -V | tail -n 1 || true)"
            if [[ -n "${latest}" && -d "${sdk}/ndk/${latest}" ]]; then
                echo "${sdk}/ndk/${latest}"
                return 0
            fi
        fi
        if [[ -d "${sdk}/ndk-bundle" ]]; then
            echo "${sdk}/ndk-bundle"
            return 0
        fi
    done
    echo "ERROR: Android NDK not found. Set ANDROID_NDK_HOME or install NDK via SDK Manager." >&2
    exit 1
}

NDK_DIR="$(resolve_ndk)"
UNAME_S="$(uname -s)"
case "${UNAME_S}" in
    Linux*)  HOST_TAG="linux-x86_64" ;;
    Darwin*) HOST_TAG="darwin-x86_64" ;;
    *)       echo "ERROR: Unsupported host OS ${UNAME_S} (use scripts/build-go-net.ps1 on Windows)" >&2; exit 1 ;;
esac

TOOLCHAIN_BIN="${NDK_DIR}/toolchains/llvm/prebuilt/${HOST_TAG}/bin"
if [[ ! -d "${TOOLCHAIN_BIN}" ]]; then
    echo "ERROR: NDK toolchain bin not found: ${TOOLCHAIN_BIN}" >&2
    exit 1
fi

JNI_LIBS_ROOT="${REPO_ROOT}/app/src/main/jniLibs"
INCLUDE_DIR="${REPO_ROOT}/app/src/main/cpp/include"
mkdir -p "${INCLUDE_DIR}"

echo "Using Go module  : ${GO_NET_DIR}"
echo "Using Android NDK: ${NDK_DIR} (API ${API_LEVEL})"

HEADER_SAVED=0
for ABI in ${ABIS}; do
    case "${ABI}" in
        arm64-v8a)
            GOARCH_VAL="arm64"
            GOARM_VAL=""
            CC_BIN="${TOOLCHAIN_BIN}/aarch64-linux-android${API_LEVEL}-clang"
            ;;
        armeabi-v7a)
            GOARCH_VAL="arm"
            GOARM_VAL="7"
            CC_BIN="${TOOLCHAIN_BIN}/armv7a-linux-androideabi${API_LEVEL}-clang"
            ;;
        x86_64)
            GOARCH_VAL="amd64"
            GOARM_VAL=""
            CC_BIN="${TOOLCHAIN_BIN}/x86_64-linux-android${API_LEVEL}-clang"
            ;;
        *)
            echo "ERROR: Unsupported ABI ${ABI}" >&2
            exit 1
            ;;
    esac

    if [[ ! -x "${CC_BIN}" ]]; then
        echo "ERROR: NDK compiler not found: ${CC_BIN}" >&2
        exit 1
    fi

    OUT_DIR="${JNI_LIBS_ROOT}/${ABI}"
    mkdir -p "${OUT_DIR}"
    OUT_SO="${OUT_DIR}/libnyadesk_net.so"
    OUT_H="${OUT_DIR}/libnyadesk_net.h"

    echo "Building libnyadesk_net.so for ${ABI} (GOARCH=${GOARCH_VAL})..."
    # -checklinkname=0 is required for Go 1.23+ on GOOS=android (wlynxg/anet linkname).
    env \
        GOOS=android \
        GOARCH="${GOARCH_VAL}" \
        ${GOARM_VAL:+GOARM="${GOARM_VAL}"} \
        CGO_ENABLED=1 \
        CC="${CC_BIN}" \
        CGO_LDFLAGS="-Wl,-soname,libnyadesk_net.so -Wl,-z,max-page-size=16384" \
        go -C "${GO_NET_DIR}" build -buildmode=c-shared -trimpath -ldflags="-s -w -checklinkname=0" -o "${OUT_SO}" ./mobile/capi

    if [[ -f "${OUT_H}" ]]; then
        if [[ "${HEADER_SAVED}" -eq 0 ]]; then
            cp -f "${OUT_H}" "${INCLUDE_DIR}/libnyadesk_net.h"
            HEADER_SAVED=1
        fi
        rm -f "${OUT_H}"
    fi
    ls -lh "${OUT_SO}"
done

echo "Done. All requested ABIs built successfully."
