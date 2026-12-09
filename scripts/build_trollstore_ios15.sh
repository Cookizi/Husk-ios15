#!/bin/bash
# Build Husk for iOS 15.0+ and package a TrollStore-ready .tipa (ad-hoc signed,
# no Apple Developer account required).
#
# NOTE: Must run on macOS with Xcode (Apple's iPhoneOS SDK, xcodebuild, swiftc,
# actool, ANGLE, and MoltenVK cannot be built inside Linux dockcross containers).
# If you don't have a Mac, use .github/workflows/build-trollstore-ios15.yml on
# GitHub Actions (macos-15 runner).
#
# Usage:
#   ./scripts/build_trollstore_ios15.sh [output.tipa]
set -euo pipefail

if [ "$(uname -s)" != "Darwin" ]; then
    echo "error: Husk requires macOS + Xcode (iPhoneOS SDK) to build." >&2
    echo "Linux containers such as dockcross cannot run xcodebuild or compile SwiftUI/ANGLE/MoltenVK for iOS." >&2
    echo "Use GitHub Actions (.github/workflows/build-trollstore-ios15.yml) or a macOS host/VM." >&2
    exit 1
fi

HUSK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$HUSK_ROOT/build/Husk-iOS15.tipa}"
export SDKMINVER=15.0
cd "$HUSK_ROOT"

step() { printf '\n\033[1;34m##### %s\033[0m\n' "$*"; }

step "check required tools"
for cmd in xcodebuild meson ninja pkg-config python3 xcodegen qemu-img cargo rustup; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "error: missing required tool '$cmd'" >&2
        exit 1
    fi
done

if ! rustup target list --installed | grep -q '^aarch64-apple-ios$'; then
    echo "==> adding Rust target aarch64-apple-ios"
    rustup target add aarch64-apple-ios
fi

step "fetch sources"
./scripts/fetch_sources.sh

step "dependencies (iOS $SDKMINVER): libffi glib pixman libucontext libslirp"
./scripts/build_ios.sh libffi glib pixman libucontext libslirp

cp build/ios-arm64/cross-darwin.meson build/ios-arm64/cross-ios-darwin.meson

if [ ! -f build/ios-arm64/sysroot/lib/libANGLE-shared.dylib ]; then
    step "ANGLE (EGL/GLES over Metal, iOS $SDKMINVER)"
    ./scripts/build_angle_ios.sh
fi

if [ ! -f build/ios-arm64/sysroot/lib/libvirglrenderer.a ]; then
    step "libepoxy + virglrenderer"
    PKG_CONFIG_LIBDIR="$HUSK_ROOT/build/ios-arm64/sysroot/lib/pkgconfig:$HUSK_ROOT/build/ios-arm64/sysroot/share/pkgconfig" \
        ./scripts/build_gpu_ios.sh
fi

step "QEMU (iOS $SDKMINVER)"
./scripts/build_ios.sh qemu

step "integrate Husk sources into QEMU, then rebuild it"
./scripts/integrate_husk.sh
./scripts/build_ios.sh qemurebuild

step "guest kernel + firmware"
./scripts/fetch_phase0_guest.sh

if [ ! -d build/ios-arm64/lib/MoltenVK.xcframework ]; then
    step "MoltenVK (Vulkan over Metal)"
    ./scripts/build_moltenvk_ios.sh
fi

step "on-device pairing (Rust, iOS $SDKMINVER)"
./scripts/build_rppairing_ios.sh

# libhuskps4.dylib is PS4-only (iOS 17.4+, never dlopen'd on iOS 15) and built
# from external repos not included in this tree. Create a minimal arm64 stub if
# absent so Xcode embedding and package_ipa.sh validation succeed cleanly.
PS4_DYLIB="$HUSK_ROOT/build/ios-arm64/lib/libhuskps4.dylib"
if [ ! -f "$PS4_DYLIB" ]; then
    step "create placeholder libhuskps4.dylib (PS4 requires iOS 17.4+, unused on iOS 15)"
    mkdir -p "$(dirname "$PS4_DYLIB")"
    SDKROOT="$(xcrun --sdk iphoneos --show-sdk-path)"
    echo "void husk_ps4_stub(void) {}" | xcrun --sdk iphoneos clang \
        -x c - -dynamiclib -arch arm64 -isysroot "$SDKROOT" \
        -target arm64-apple-ios15.0 \
        -install_name @rpath/libhuskps4.dylib \
        -o "$PS4_DYLIB"
fi

# StikJIT.xcframework's .swiftinterface uses Swift 6.4's `Module::Type` selector
# syntax, which Xcode 26.3 (Swift 6.2/6.3) rejects. Normalize `::` selectors so
# older Xcode 26.x releases can import StikJIT cleanly.
for si in "$HUSK_ROOT"/src/app/Frameworks/StikJIT.xcframework/ios-arm64/StikJIT.framework/Modules/StikJIT.swiftmodule/*.swiftinterface; do
    if grep -q '::' "$si" 2>/dev/null; then
        sed -i '' \
            -e 's/StikJIT::StikJIT\.StikJIT:://g' \
            -e 's/StikJIT:://g' \
            -e 's/Swift::/Swift./g' \
            -e 's/Foundation::/Foundation./g' \
            -e 's/_Concurrency::/_Concurrency./g' \
            "$si"
    fi
done

step "build & package TrollStore .tipa (ad-hoc signed, TrollStore-safe entitlements)"
mkdir -p "$(dirname "$OUT")"
./scripts/package_ipa.sh --trollstore "$OUT"

echo ""
echo "Done! Install this file directly with TrollStore:"
echo "  $OUT"
