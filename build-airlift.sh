#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-18.0}"

if ! command -v cargo >/dev/null 2>&1; then
    echo "Rust/Cargo is required. Install rustup first." >&2
    exit 1
fi
if ! command -v xcodebuild >/dev/null 2>&1; then
    echo "Xcode command line tools are required to package AirliftFFI.xcframework." >&2
    exit 1
fi

rustup target add aarch64-apple-ios aarch64-apple-ios-sim
cd "$ROOT/rust-core"
cargo build --release --target aarch64-apple-ios
cargo build --release --target aarch64-apple-ios-sim

cd "$ROOT"
rm -rf "$ROOT/AirliftFFI.xcframework"
xcodebuild -create-xcframework \
    -library "$ROOT/rust-core/target/aarch64-apple-ios/release/libairlift_ffi.a" \
    -headers "$ROOT/rust-core/include" \
    -library "$ROOT/rust-core/target/aarch64-apple-ios-sim/release/libairlift_ffi.a" \
    -headers "$ROOT/rust-core/include" \
    -output "$ROOT/AirliftFFI.xcframework"

echo "AirliftFFI.xcframework built successfully."
