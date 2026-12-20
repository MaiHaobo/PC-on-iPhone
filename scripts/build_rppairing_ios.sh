#!/bin/bash
# Builds libpoi_rppairing.a, the on-device remote pairing bridge behind
# built-in StikJIT (JITPairing/, used by Platform/iOS/JITOnDevicePairing.swift).
# Output goes to build/ios-arm64/lib, where the iOS target already searches
# for libraries. Needs rustup and the aarch64-apple-ios target (added here if
# missing). The C interface is JITPairing/poi_rppairing.h.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CRATE="$ROOT/JITPairing"
OUT="$ROOT/build/ios-arm64/lib"
TARGET=aarch64-apple-ios
# Match the app's deployment target (Build.xcconfig / project settings), or
# the linker warns about every object built for a newer iOS.
export IPHONEOS_DEPLOYMENT_TARGET=15.0

if ! command -v cargo >/dev/null 2>&1; then
    echo "error: cargo not found; install Rust from https://rustup.rs first" >&2
    exit 1
fi

if ! rustup target list --installed 2>/dev/null | grep -qx "$TARGET"; then
    echo "-> installing rust target $TARGET"
    rustup target add "$TARGET"
fi

cd "$CRATE"
cargo build --release --locked --target "$TARGET"
mkdir -p "$OUT"
cp "target/$TARGET/release/libpoi_rppairing.a" "$OUT/libpoi_rppairing.a"
echo "-> build/ios-arm64/lib/libpoi_rppairing.a"
