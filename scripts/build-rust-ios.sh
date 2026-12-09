#!/usr/bin/env bash
# Builds `libnotator_core.a` for iOS/iPadOS (`aarch64-apple-ios` and optionally `aarch64-apple-ios-sim`)
# on Linux (via omarchy-apple-dev/rust/ios-env.sh) or macOS (native rustup/Xcode).
#
# Usage:
#   ./scripts/build-rust-ios.sh              # release build for aarch64-apple-ios
#   ./scripts/build-rust-ios.sh --sim        # also build aarch64-apple-ios-sim
#   ./scripts/build-rust-ios.sh --sim-only   # build only aarch64-apple-ios-sim
#   ./scripts/build-rust-ios.sh --debug      # debug profile
#   ./scripts/build-rust-ios.sh --no-sync    # skip syncing header/staticlib into ios/
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -d "$HOME/.cargo/bin" ]; then
  export PATH="$HOME/.cargo/bin:$PATH"
fi

PROFILE="release"
CARGO_PROFILE_FLAG="--release"
BUILD_DEVICE=1
BUILD_SIM=0
SYNC_IOS=1

for arg in "$@"; do
  case "$arg" in
    --sim)
      BUILD_SIM=1
      ;;
    --sim-only)
      BUILD_DEVICE=0
      BUILD_SIM=1
      ;;
    --debug)
      PROFILE="debug"
      CARGO_PROFILE_FLAG=""
      ;;
    --release)
      PROFILE="release"
      CARGO_PROFILE_FLAG="--release"
      ;;
    --no-sync)
      SYNC_IOS=0
      ;;
    -h|--help)
      sed -n '2,10p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

# Configure Linux -> Darwin cross-compilation environment when running on Linux.
if [ "$(uname -s)" = "Linux" ]; then
  IOS_ENV="${OMARCHY_APPLE_DEV_RUST_ENV:-$HOME/.local/share/omarchy-apple-dev/rust/ios-env.sh}"
  if [ ! -f "$IOS_ENV" ]; then
    echo "error: missing $IOS_ENV (install omarchy-apple-dev first)" >&2
    exit 1
  fi
  if [ "$BUILD_DEVICE" -eq 1 ]; then
    export IOS_ENV_TARGET="device"
  else
    export IOS_ENV_TARGET="sim"
  fi
  # shellcheck disable=SC1090
  . "$IOS_ENV"
fi

ensure_target() {
  local target="$1"
  if command -v rustup >/dev/null 2>&1; then
    if ! rustup target list --installed | grep -qx "$target"; then
      echo "Installing missing Rust target: $target"
      rustup target add "$target"
    fi
  fi
}

build_target() {
  local target="$1"
  ensure_target "$target"
  echo "Building notator-core ($PROFILE) for $target..."
  (
    cd "$REPO_ROOT"
    if [ -n "$CARGO_PROFILE_FLAG" ]; then
      cargo build -p notator-core --target "$target" "$CARGO_PROFILE_FLAG"
    else
      cargo build -p notator-core --target "$target"
    fi
  )
  local lib_path="$REPO_ROOT/target/$target/$PROFILE/libnotator_core.a"
  if [ ! -f "$lib_path" ]; then
    echo "error: expected staticlib not found at $lib_path" >&2
    exit 1
  fi
  echo "Built: $lib_path ($(du -h "$lib_path" | cut -f1))"
}

if [ "$BUILD_DEVICE" -eq 1 ]; then
  build_target "aarch64-apple-ios"
fi

if [ "$BUILD_SIM" -eq 1 ]; then
  build_target "aarch64-apple-ios-sim"
fi

if [ "$SYNC_IOS" -eq 1 ] && [ -d "$REPO_ROOT/ios" ]; then
  HEADER_SRC="$REPO_ROOT/crates/notator-core/include/notator_core.h"
  HEADER_DST="$REPO_ROOT/ios/Sources/CNotatorCore/include/notator_core.h"
  VENDOR_DIR="$REPO_ROOT/ios/Vendor"

  mkdir -p "$(dirname "$HEADER_DST")" "$VENDOR_DIR"
  cp "$HEADER_SRC" "$HEADER_DST"

  if [ "$BUILD_DEVICE" -eq 1 ]; then
    cp "$REPO_ROOT/target/aarch64-apple-ios/$PROFILE/libnotator_core.a" "$VENDOR_DIR/libnotator_core.a"
    echo "Synced device staticlib -> $VENDOR_DIR/libnotator_core.a"
  elif [ "$BUILD_SIM" -eq 1 ]; then
    cp "$REPO_ROOT/target/aarch64-apple-ios-sim/$PROFILE/libnotator_core.a" "$VENDOR_DIR/libnotator_core.a"
    echo "Synced simulator staticlib -> $VENDOR_DIR/libnotator_core.a"
  fi

  if [ "$BUILD_DEVICE" -eq 1 ] && [ "$BUILD_SIM" -eq 1 ]; then
    mkdir -p "$VENDOR_DIR/sim"
    cp "$REPO_ROOT/target/aarch64-apple-ios-sim/$PROFILE/libnotator_core.a" "$VENDOR_DIR/sim/libnotator_core.a"
    echo "Synced simulator staticlib -> $VENDOR_DIR/sim/libnotator_core.a"
  fi

  echo "Synced header -> $HEADER_DST"
fi
