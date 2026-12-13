#!/bin/sh
# Manual (outside Xcode) Rust iOS build: make ios-device / make ios-sim.
# Requires the iOS SDKs, which ship only with Xcode.
set -eu

TARGET="${1:?usage: build-rust-target.sh <aarch64-apple-ios|aarch64-apple-ios-sim>}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

CARGO=""
RUSTC=""
for cand in "$HOME"/.rustup/toolchains/*/bin/cargo; do
    if [ -x "$cand" ]; then
        CARGO="$cand"
        RUSTC="$(dirname "$cand")/rustc"
        break
    fi
done
[ -z "$CARGO" ] && CARGO="$(command -v cargo)"
[ -n "$RUSTC" ] && export RUSTC
RUSTUP=""
[ -x "$HOME/.cargo/bin/rustup" ] && RUSTUP="$HOME/.cargo/bin/rustup"
[ -z "$RUSTUP" ] && RUSTUP="$(command -v rustup || true)"
[ -n "$RUSTUP" ] && "$RUSTUP" target add "$TARGET"
"$CARGO" build --release --manifest-path "$ROOT/rust-core/Cargo.toml" --target "$TARGET" --lib
mkdir -p "$ROOT/BundleLibraries"
cp "$ROOT/rust-core/target/$TARGET/release/libprink_core.a" "$ROOT/BundleLibraries/libprink_core.a"
echo "Built: $ROOT/BundleLibraries/libprink_core.a ($TARGET)"
