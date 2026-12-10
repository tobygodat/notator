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

strip_clang_rt_duplicates() {
  local archive="$1"
  local rt_name="$2" # libclang_rt.ios.a | libclang_rt.iossim.a
  local ar_bin nm_bin rt_lib=""

  ar_bin="$(command -v llvm-ar || command -v ar)"
  nm_bin="$(command -v llvm-nm || command -v nm)"

  # Locate Clang's runtime archive so we prune only compiler-rt objects already provided by Clang.
  # xtool (and Xcode targets using -all_load) force-load every member of libnotator_core.a, which
  # otherwise causes Rust's bundled C/asm compiler_builtins objects to collide with libclang_rt.
  local candidates=(
    "$HOME/.config/swiftpm/swift-sdks/darwin.artifactbundle/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/clang/lib/darwin/$rt_name"
  )
  if [ "$(uname -s)" = "Darwin" ] && command -v xcrun >/dev/null 2>&1; then
    local clang_res
    clang_res="$(xcrun clang -print-resource-dir 2>/dev/null || true)"
    if [ -n "$clang_res" ]; then
      candidates+=("$clang_res/lib/darwin/$rt_name")
    fi
  fi

  for cand in "${candidates[@]}"; do
    if [ -f "$cand" ]; then
      rt_lib="$cand"
      break
    fi
  done

  local to_delete=""
  if [ -n "$rt_lib" ] && [ -n "$nm_bin" ]; then
    to_delete="$(
      awk '
        FNR == NR {
          if (NF >= 3 && $(NF-1) != "U" && $(NF-1) != "W") rt[$NF] = 1
          next
        }
        NF >= 3 && $(NF-1) != "U" && $(NF-1) != "W" {
          n = split($1, a, ":")
          if (n >= 2) {
            member = a[2]
            if (member !~ /\.rcgu\.o$/ && ($NF in rt)) {
              dup[member] = 1
            }
          }
        }
        END {
          for (m in dup) print m
        }
      ' \
      <("$nm_bin" --defined-only -g -A "$rt_lib" 2>/dev/null) \
      <("$nm_bin" --defined-only -g -A "$archive" 2>/dev/null)
    )"
  else
    # Fallback when libclang_rt cannot be inspected directly: strip non-Rust compiler-rt C/asm builtins.
    to_delete="$("$ar_bin" t "$archive" | grep -v '\.rcgu\.o$' || true)"
  fi

  if [ -n "$to_delete" ]; then
    printf '%s\n' "$to_delete" | xargs "$ar_bin" d "$archive"
    "$ar_bin" s "$archive"
  fi
}

if [ "$SYNC_IOS" -eq 1 ] && [ -d "$REPO_ROOT/ios" ]; then
  HEADER_SRC="$REPO_ROOT/crates/notator-core/include/notator_core.h"
  HEADER_DST="$REPO_ROOT/ios/Sources/CNotatorCore/include/notator_core.h"
  VENDOR_DIR="$REPO_ROOT/ios/Vendor"

  mkdir -p "$(dirname "$HEADER_DST")" "$VENDOR_DIR"
  cp "$HEADER_SRC" "$HEADER_DST"

  if [ "$BUILD_DEVICE" -eq 1 ]; then
    cp "$REPO_ROOT/target/aarch64-apple-ios/$PROFILE/libnotator_core.a" "$VENDOR_DIR/libnotator_core.a"
    strip_clang_rt_duplicates "$VENDOR_DIR/libnotator_core.a" "libclang_rt.ios.a"
    echo "Synced device staticlib -> $VENDOR_DIR/libnotator_core.a"
  elif [ "$BUILD_SIM" -eq 1 ]; then
    cp "$REPO_ROOT/target/aarch64-apple-ios-sim/$PROFILE/libnotator_core.a" "$VENDOR_DIR/libnotator_core.a"
    strip_clang_rt_duplicates "$VENDOR_DIR/libnotator_core.a" "libclang_rt.iossim.a"
    echo "Synced simulator staticlib -> $VENDOR_DIR/libnotator_core.a"
  fi

  if [ "$BUILD_DEVICE" -eq 1 ] && [ "$BUILD_SIM" -eq 1 ]; then
    mkdir -p "$VENDOR_DIR/sim"
    cp "$REPO_ROOT/target/aarch64-apple-ios-sim/$PROFILE/libnotator_core.a" "$VENDOR_DIR/sim/libnotator_core.a"
    strip_clang_rt_duplicates "$VENDOR_DIR/sim/libnotator_core.a" "libclang_rt.iossim.a"
    echo "Synced simulator staticlib -> $VENDOR_DIR/sim/libnotator_core.a"
  fi

  echo "Synced header -> $HEADER_DST"
fi
