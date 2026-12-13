#!/bin/sh
# Builds the Rust static library for the active Xcode destination and places
# it where the linker looks (BundleLibraries/libprink_core.a).
# Runs as an Xcode build phase before "Compile Sources".
set -eu

if [ "${ACTION:-}" = "indexbuild" ]; then
    exit 0
fi

# SRCROOT is provided by Xcode; fall back to this script's parent directory
# when run manually or from CI.
SRCROOT="${SRCROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RUST_DIR="$SRCROOT/rust-core"
OUT_DIR="${SRCROOT}/BundleLibraries"
mkdir -p "$OUT_DIR"

# Prefer a rustup toolchain's cargo+rustc pair, pinning RUSTC explicitly:
# a Homebrew cargo/rustc earlier on PATH cannot see rustup-installed iOS
# std libraries (observed in practice — plain `cargo build --target
# aarch64-apple-ios` then fails with "can't find crate for std").
CARGO=""
RUSTC=""
for cand in "$HOME"/.rustup/toolchains/*/bin/cargo; do
    if [ -x "$cand" ]; then
        CARGO="$cand"
        RUSTC="$(dirname "$cand")/rustc"
        break
    fi
done
if [ -z "$CARGO" ] && command -v cargo >/dev/null 2>&1; then
    CARGO="$(command -v cargo)"
fi
if [ -z "$CARGO" ]; then
    echo "error: cargo not found. Install Rust: https://rustup.rs" >&2
    exit 1
fi
[ -n "$RUSTC" ] && export RUSTC
RUSTUP=""
[ -x "$HOME/.cargo/bin/rustup" ] && RUSTUP="$HOME/.cargo/bin/rustup"
[ -z "$RUSTUP" ] && RUSTUP="$(command -v rustup || true)"

# Device or simulator target depending on the Xcode build destination.
case "${EFFECTIVE_PLATFORM_NAME:-}" in
    -iphonesimulator) TARGET="aarch64-apple-ios-sim" ;;
    *)                TARGET="aarch64-apple-ios" ;;
esac

[ -n "$RUSTUP" ] && "$RUSTUP" target add "$TARGET" >/dev/null

case "${CONFIGURATION:-Debug}" in
    Debug) PROFILE_DIR="debug"; PROFILE_ARG="" ;;
    *)     PROFILE_DIR="release"; PROFILE_ARG="--release" ;;
esac

echo "Building prink-core for $TARGET ($PROFILE_DIR)…"
# shellcheck disable=SC2086
"$CARGO" build --manifest-path "$RUST_DIR/Cargo.toml" $PROFILE_ARG --target "$TARGET" --lib

cp "$RUST_DIR/target/$TARGET/$PROFILE_DIR/libprink_core.a" "$OUT_DIR/libprink_core.a"
echo "prink-core ready: $OUT_DIR/libprink_core.a"
