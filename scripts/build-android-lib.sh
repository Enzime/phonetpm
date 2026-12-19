#!/usr/bin/env bash
# Builds libphonetpm_mobile.so for Android ABIs and regenerates the Kotlin
# UniFFI bindings. Run inside `nix develop`.
#
# --nix takes the libraries and bindings from the flake's crane packages
# (android-jnilibs, android-bindings) instead of cargo-ndk, and needs no
# `nix develop`: release, arm64-v8a and x86_64 only. CI uses this.
set -euo pipefail
cd "$(dirname "$0")/.."

NIX=
case ${1:-} in
    --nix) NIX=1 ;;
    "") ;;
    *) echo "usage: $0 [--nix]" >&2; exit 1 ;;
esac

PROFILE=${PROFILE:-release}
ABIS=${ABIS:-"arm64-v8a x86_64"}
JNI_DIR=android/app/src/main/jniLibs
KT_DIR=android/app/src/main/java

if [[ $NIX ]]; then
    nix_out() { nix build --no-link --print-out-paths ".#$1"; }
    JNILIBS=$(nix_out android-jnilibs)
    BINDINGS=$(nix_out android-bindings)
    rm -rf "$JNI_DIR" "$KT_DIR/uniffi"
    mkdir -p "$JNI_DIR" "$KT_DIR"
    # Writable copies: the store's are read-only.
    cp -r --no-preserve=mode "$JNILIBS"/. "$JNI_DIR/"
    cp -r --no-preserve=mode "$BINDINGS"/. "$KT_DIR/"
    echo "native libs: $JNI_DIR"
    echo "bindings:    $KT_DIR/uniffi/phonetpm_mobile/phonetpm_mobile.kt"
    exit 0
fi

# host dev build of the cdylib is used by bindgen to extract metadata
# (release strips symbols, which removes the metadata section)
cargo build -p phonetpm-mobile --lib

# shellcheck disable=SC2086
cargo ndk -o "$JNI_DIR" $(for a in $ABIS; do printf -- '-t %s ' "$a"; done) \
    build -p phonetpm-mobile --lib --${PROFILE}
# iroh ships extra crate-types; only our cdylib is needed at runtime
find "$JNI_DIR" -name 'libiroh*.so' -delete

cargo run -p uniffi-bindgen -- generate \
    --library target/debug/libphonetpm_mobile.so \
    --language kotlin \
    --out-dir "$KT_DIR"

echo "native libs: $JNI_DIR"
echo "bindings:    $KT_DIR/uniffi/phonetpm_mobile/phonetpm_mobile.kt"
