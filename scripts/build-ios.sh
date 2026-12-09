#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IOS_DIR="$ROOT_DIR/ios"
CONFIGURATION="${CONFIGURATION:-release}"
TARGET_MODE="${1:-device}" # device | simulator

# 1. Build the Rust staticlib (libnotator_core.a) and place it in ios/Vendor/
if [ -x "$ROOT_DIR/scripts/build-rust-ios.sh" ]; then
    RUST_FLAGS=()
    case "$TARGET_MODE" in
        device)
            ;;
        simulator)
            RUST_FLAGS+=(--sim-only)
            ;;
        *)
            echo "error: unsupported target mode '$TARGET_MODE' (expected 'device' or 'simulator')" >&2
            exit 1
            ;;
    esac
    case "$CONFIGURATION" in
        debug)
            RUST_FLAGS+=(--debug)
            ;;
        release)
            RUST_FLAGS+=(--release)
            ;;
        *)
            echo "error: unsupported CONFIGURATION '$CONFIGURATION' (expected 'release' or 'debug')" >&2
            exit 1
            ;;
    esac
    echo "==> Building Rust core ($TARGET_MODE, $CONFIGURATION)..."
    "$ROOT_DIR/scripts/build-rust-ios.sh" "${RUST_FLAGS[@]}"
else
    echo "error: scripts/build-rust-ios.sh not found or not executable" >&2
    exit 1
fi

# 2. Build the native Swift 6 / Metal iPadOS app
case "$(uname -s)" in
    Linux)
        # Keep Swift's bundled clang ahead of system clang for Darwin SDK builds
        if command -v swift >/dev/null 2>&1; then
            SWIFT_BIN_DIR="$(dirname "$(readlink -f "$(command -v swift)")")"
            export PATH="$SWIFT_BIN_DIR:$HOME/.local/bin:$PATH"
        fi
        ulimit -n 65536 2>/dev/null || true

        cd "$IOS_DIR"
        if [ "$TARGET_MODE" = "simulator" ]; then
            echo "==> Building NotatorApp for iOS Simulator via xtool..."
            xtool dev build --configuration "$CONFIGURATION" --triple arm64-apple-ios-simulator
        else
            echo "==> Building NotatorApp for iPadOS/iOS device via xtool..."
            xtool dev build --configuration "$CONFIGURATION"
        fi
        ;;
    Darwin)
        cd "$IOS_DIR"
        if command -v xcodebuild >/dev/null 2>&1; then
            DEST="generic/platform=iOS"
            [ "$TARGET_MODE" = "simulator" ] && DEST="generic/platform=iOS Simulator"
            echo "==> Building NotatorApp via xcodebuild ($DEST)..."
            xcodebuild -scheme NotatorApp -destination "$DEST" -configuration "$(echo "$CONFIGURATION" | awk '{print toupper(substr($0,1,1)) substr($0,2)}')" build
        else
            echo "==> Building NotatorApp via swift build..."
            swift build -c "$CONFIGURATION"
        fi
        ;;
    *)
        echo "Unsupported host OS: $(uname -s)" >&2
        exit 1
        ;;
esac

echo "==> Notator iPadOS build succeeded."
