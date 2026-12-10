<img src="assets/icon.svg" width="64" height="64" alt="Notator icon">

# Notator

Notator is an ultra-lightweight, low-latency iPadOS Apple Pencil note-taking app. It combines GoodNotes-grade handwriting responsiveness with Noteful-class memory and battery restraint, wrapped in warm, minimal iPadOS chrome.

## Architecture highlights

- **Rust core (`crates/notator-core`)**: Owns deterministic ink math, One-Euro smoothing, centripetal Catmull-Rom spline resampling, brush geometry tessellation, zero-ML Scribble-to-Erase, Hold-to-Snap shape fitting, 2D spatial indexing, compact quantized stroke compression, and SQLite WAL persistence. Exposed over a C ABI (`notator_core.h`).
- **Native Swift 6 and Metal shell (`ios/`)**: Owns 240Hz `UITouch` capture (`coalescedTouches`, `predictedTouches`, `touchesEstimatedPropertiesUpdated`), Apple Pencil Pro hover, barrel roll, and squeeze interactions, a demand-driven 120Hz `CAMetalLayer` compositor with a 64 MB LRU tile cache, vector PDF export, and SwiftUI floating chrome.
- **Documentation**: Read [PRODUCT.md](PRODUCT.md) for positioning, [DESIGN.md](DESIGN.md) for the visual system, [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for module layout and data flow, and [docs/adr/0001-rust-core-swift-metal.md](docs/adr/0001-rust-core-swift-metal.md) for why this stack was chosen.

## Prerequisites

### Linux (Omarchy or Ubuntu with `omarchy-apple-dev`)

- Rust toolchain (`rustc`, `cargo`, `rustup`) with `aarch64-apple-ios` and `aarch64-apple-ios-sim` targets installed.
- Swift 6 toolchain with the `darwin` Swift SDK and `xtool` configured (`xtool auth`).
- `omarchy-apple-dev` Rust helpers at `~/.local/share/omarchy-apple-dev/rust/`.

Run the worktree check script to verify dependencies and install missing Rust iOS targets:

```bash
./scripts/setup-worktree.sh
```

### macOS

- Xcode with iOS/iPadOS SDKs and Swift 6.
- Rust toolchain with `aarch64-apple-ios` and `aarch64-apple-ios-sim` targets (`rustup target add aarch64-apple-ios aarch64-apple-ios-sim`).

## Build and test

Run Rust unit tests and lint checks locally on Linux or macOS:

```bash
export PATH="$HOME/.cargo/bin:$PATH"
cargo test --workspace
cargo clippy --workspace --all-targets -- -D warnings
```

Cross-compile the Rust static library (`libnotator_core.a`) and sync the C header into the iOS package:

```bash
./scripts/build-rust-ios.sh
```

Build the iPadOS app (`xtool dev build` on Linux, SwiftPM or `xcodebuild` on macOS):

```bash
./scripts/build-ios.sh
```

On Linux, Metal shaders compile at first launch via `MTLDevice.makeLibrary(source:options:)` and cache into an on-device `MTLBinaryArchive`, so no offline macOS `metal` compiler is required.

## Running on iPad

- **iPad Simulator**: Build and launch from macOS (or a linked Mac over Tailscale) because Linux does not ship an iPadOS simulator.
- **Physical iPad**: Register the iPad UDID on your Apple Developer account to install dev builds via `xtool` or over-the-air Tailscale install, or upload to TestFlight via `xtool` without UDID registration.

## TestFlight

On macOS, install XcodeGen (`brew install xcodegen`) and add the Apple Distribution identity and the App Store provisioning profile for `com.tobygodat.notator` to Xcode. Run the release script with the next available build number:

```bash
./scripts/build-testflight.sh 2
```

The script prints the path to the signed IPA under `ios/build/testflight/`. Set `DEVELOPMENT_TEAM` or `PROVISIONING_PROFILE_SPECIFIER` to use different signing settings. Upload the IPA to the Notator by Toby app record using Transporter or `xcrun altool`, then add the processed build to the Toby internal testing group in App Store Connect.
