#!/usr/bin/env bash
# Builds libphonetpm_mobile.a for iOS into ios/PhonetpmCore.xcframework and
# regenerates the Swift UniFFI bindings. Run on macOS inside `nix develop`.
#
# --nix takes the libraries and bindings from the flake's crane packages
# instead of cargo, and needs no `nix develop`: release, arm64 simulator
# only, and Nix's sandbox must be relaxed or off. CI uses this.
set -euo pipefail
cd "$(dirname "$0")/.."

NIX=
case ${1:-} in
    --nix) NIX=1 ;;
    "") ;;
    *) echo "usage: $0 [--nix]" >&2; exit 1 ;;
esac

if [[ $(uname) != Darwin ]] || ! command -v xcodebuild >/dev/null; then
    echo "build-ios-lib.sh needs macOS with Xcode (xcodebuild)" >&2
    exit 1
fi

OUT=ios/PhonetpmCore.xcframework
GEN_DIR=ios/Generated
LIB=libphonetpm_mobile.a

if [[ $NIX ]]; then
    nix_out() { nix build --no-link --print-out-paths ".#$1"; }
    DEVICE_DIR=target/ios-nix/device
    SIM_DIR=target/ios-nix/sim
    mkdir -p "$DEVICE_DIR" "$SIM_DIR"
    install -m644 "$(nix_out ios-lib-device)/lib/$LIB" "$DEVICE_DIR/"
    install -m644 "$(nix_out ios-lib-sim)/lib/$LIB" "$SIM_DIR/"
    BINDINGS=$(nix_out ios-bindings)
    rm -rf "$GEN_DIR"
    mkdir -p "$GEN_DIR"
    install -m644 "$BINDINGS"/* "$GEN_DIR/"
else
    if ! command -v lipo >/dev/null; then
        echo "build-ios-lib.sh needs lipo from Xcode" >&2
        exit 1
    fi
    PROFILE=${PROFILE:-release}
    case $PROFILE in
        release) PROFILE_FLAG=--release ;;
        debug) PROFILE_FLAG= ;;
        *) echo "PROFILE must be release or debug" >&2; exit 1 ;;
    esac
    DEVICE_TARGET=aarch64-apple-ios
    SIM_TARGETS=${SIM_TARGETS:-"aarch64-apple-ios-sim x86_64-apple-ios"}

    # A nix stdenv shell points these at nixpkgs' macOS SDK, which cannot build
    # for iOS. A DEVELOPER_DIR you set yourself (to pick an Xcode) is kept.
    [[ ${SDKROOT:-} == /nix/store/* ]] && unset SDKROOT
    [[ ${DEVELOPER_DIR:-} == /nix/store/* ]] && unset DEVELOPER_DIR
    export IPHONEOS_DEPLOYMENT_TARGET=16.0
    # rust-overlay's Rust brings nixpkgs' wrapped clang, which adds macOS flags
    # and SDKs; compiling and linking for the iOS targets must use Xcode's clang.
    XCODE_CC=$(/usr/bin/xcrun -f clang)
    for t in $DEVICE_TARGET $SIM_TARGETS; do
        v=${t//-/_}
        V=$(echo "$v" | tr a-z A-Z)
        export "CC_$v=$XCODE_CC" "AR_$v=$(/usr/bin/xcrun -f ar)" "CARGO_TARGET_${V}_LINKER=$XCODE_CC"
    done

    # Only the staticlib: the crate also declares a cdylib, which iOS does not use.
    build() {
        cargo rustc -p phonetpm-mobile --lib --crate-type staticlib $PROFILE_FLAG --target "$1"
    }
    build "$DEVICE_TARGET"
    SIM_LIBS=()
    for t in $SIM_TARGETS; do
        build "$t"
        SIM_LIBS+=("target/$t/$PROFILE/$LIB")
    done
    if [[ ${#SIM_LIBS[@]} -eq 0 ]]; then
        echo "SIM_TARGETS is empty; at least one simulator target is needed" >&2
        exit 1
    fi

    # The simulator slices share one platform in the XCFramework.
    SIM_DIR=target/ios-sim/$PROFILE
    mkdir -p "$SIM_DIR"
    lipo -create "${SIM_LIBS[@]}" -output "$SIM_DIR/$LIB"
    DEVICE_DIR=target/$DEVICE_TARGET/$PROFILE

    rm -rf "$GEN_DIR"
    # The bindings come from the metadata in the device library itself.
    cargo run -p uniffi-bindgen -- generate \
        "$DEVICE_DIR/$LIB" \
        --language swift \
        --out-dir "$GEN_DIR"
fi

# The header and module map let Swift `import phonetpm_mobileFFI`.
HEADERS=target/ios-headers
rm -rf "$HEADERS"
mkdir -p "$HEADERS"
cp "$GEN_DIR/phonetpm_mobileFFI.h" "$HEADERS/"
cp "$GEN_DIR/phonetpm_mobileFFI.modulemap" "$HEADERS/module.modulemap"

rm -rf "$OUT"
xcodebuild -create-xcframework \
    -library "$DEVICE_DIR/$LIB" -headers "$HEADERS" \
    -library "$SIM_DIR/$LIB" -headers "$HEADERS" \
    -output "$OUT"

echo "xcframework: $OUT"
echo "bindings:    $GEN_DIR/phonetpm_mobile.swift"
