#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
mkdir -p .build
build=$(mktemp -d "$PWD/.build/pen-tip.XXXXXX")
export TMPDIR="$build"
export CLANG_MODULE_CACHE_PATH="$PWD/.build/cache"
app=ios/Sources/NotatorApp
# Compile the exact generator and its RNG, excluding UIKit-dependent gesture scoring.
sed '/^extension HandwritingReplay/,$d' "$app/Benchmark/HandwritingReplay.swift" > "$build/Replay.swift"
sed -n '/^struct SplitMix64 {/,/^}/p' "$app/Benchmark/InkBenchmarkRunner.swift" >> "$build/Replay.swift"
compiler=(swiftc)
if [[ $(uname -s) == Darwin ]]; then compiler=(xcrun --sdk macosx swiftc); fi
"${compiler[@]}" -swift-version 6 -O -D NOTATOR_LOCAL_ONLY -D NOTATOR_PEN_PREVIEW \
    -I ios/Sources/CNotatorCore/include "$app/Metal/PenTipMotion.swift" \
    "$build/Replay.swift" ios/Tests/PenTipReplay/main.swift -o "$build/check"
"$build/check"
