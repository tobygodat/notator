<img src="assets/icon.svg" width="64" height="64" alt="Notator icon">

# Notator

Notator is a lightweight, low-latency iPadOS note-taking app for Apple Pencil, with a Rust ink and storage core and a native Swift and Metal shell.

[PRODUCT.md](PRODUCT.md) covers positioning, [DESIGN.md](DESIGN.md) the design rules, [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) the technical constraints and [docs/AGENT_SHARING.md](docs/AGENT_SHARING.md) how to share a notebook with an agent.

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
- **Physical iPad**: Register the iPad UDID on your Apple Developer account to install dev builds via `xtool` or over-the-air Tailscale install. [TestFlight](#testflight) builds need no UDID.

## Replay handwriting

Choose **More Options → Replay Handwriting** in a note, or launch with `--replay-handwriting`. The replay feeds seeded 240 Hz traces through the ink engine and gesture rules on a temporary page. Hardware palm classification and physical contact latency still need a real Pencil.

### Run in the background on a Mac

Run `./scripts/test-ink-simulator.py` on an Apple silicon Mac with Xcode, an iOS Simulator runtime supporting the 12.9-inch iPad Pro (6th generation), XcodeGen, Python 3 and Rust. The runner creates or reuses **Notator Ink Lab**. It runs XCTest without opening Simulator.app, with a simulator-only destination and bundle ID, a temporary database and a separate build directory. Other worktrees wait for the same virtual iPad. A missing runtime stops the run.

The command prints a directory under `ios/build/InkSimulator/` containing the XCTest result, a Metal render and a JSON report for each tool. The live test drives both passes through the display loop. The render test also drives a fixed clock at 60 and 120 Hz. Compare the rendered ink, gesture checks and cleanup across builds. Use simulator timing only to diagnose the simulator.

## Measure canvas performance

From an open note, choose **More Options → Run 120Hz Benchmark**. The suite creates a temporary 200-stroke page, zooms to width and back, then draws the same 50-, 200-, 600-, and 1,500-sample paths with Pen, Pencil, and Highlighter. It starts on the same type of background as the open page. In the results, **Run Again** lets you choose dotted paper or a generated vector PDF. **Copy JSON** exports all workload rows. The app also writes the report to its Documents directory as `notator-bench-latest.json`.

For automated Release runs, launch with `--perf-bench --perf-bench-iterations=5`. Add `--perf-bench-pdf` for the PDF fixture. Compare matching workload versions, page types, input loops, display rates and thermal conditions. Check `validationFailures`, frame counts, and missing or failed presentations before interpreting percentiles. Each workload reports CPU render wall time (including in-flight waits), GPU time, bytes copied into Metal vertex buffers, and the portion spent restoring committed ink over a live highlighter. Hardware reports include intervals between presented frames and frame-start-to-presentation latency.

Use the physical Pencil latency recorder with a real Pencil for contact-to-presentation measurements. It reports first contact separately from continuous writing, and splits continuous results by the update phase that rendered the frame. The synthetic suite feeds the ink engine directly.

## TestFlight

Ship one build to **all existing internal and external groups**. On macOS, install XcodeGen and Node.js 22 or newer. Add the Apple Distribution identity and provisioning profile for `com.tobygodat.notator` to Xcode. Set `DEVELOPMENT_TEAM` or `PROVISIONING_PROFILE_SPECIFIER` to override the signing defaults.

The distribution command reads the App Store Connect team key from macOS Keychain. Set `ASC_KEYCHAIN_SERVICE` or run `git config --local notator.ascKeychainService SERVICE_NAME` once. The service uses generic password accounts `key-id`, `issuer-id` and `p8` (base64-encoded private key file). Keep the credentials in Keychain.

1. Package the approved source with the next available build number. Upload the printed IPA using Transporter or `xcrun altool` and wait for processing.
2. Run `ship` with the exact version, build number and testing notes. It adds missing group assignments, preserves older builds and submits a new build for TestFlight review. Rerunning it skips existing assignments and submissions.
3. Confirm with the read-only `verify` command. Pending review, a missing group assignment or a current tester outside every group returns a nonzero exit code. Recheck after approval. Report tester availability separately from installation.

```bash
./scripts/build-testflight.sh 23
# After uploading the signed IPA and waiting for processing
node scripts/testflight.mjs ship 0.1.0 23 "Try writing on a PDF and pinching to zoom."
node scripts/testflight.mjs verify 0.1.0 23
```

Run `node --test scripts/testflight.test.mjs` for offline distribution checks.
