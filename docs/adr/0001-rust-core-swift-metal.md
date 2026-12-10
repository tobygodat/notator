# 0001. Rust core with thin native Swift 6 and Metal shell

Status: Accepted, 2026-12-09

## Context

Notator is an iPadOS Apple Pencil note-taking app targeting GoodNotes-grade handwriting responsiveness (~9 ms touch-to-photon, 240Hz input, 120Hz ProMotion display) at Noteful's resource budget (under 80 MB total RAM, 0% idle GPU). It must also build and run core unit tests cleanly from a Linux development workstation (`omarchy-apple-dev` + `xtool` + Rust) as well as macOS.

This also requires evaluating whether to follow the repo standard's native desktop default (`gpui-fast`) or choose an iPadOS-native stack.

In December 2026, we inspected source code, crates.io releases, GitHub repositories, and Apple WebKit behavior across every serious candidate:

- **NitroUI** (launched Dec 1, 2026): Runs React/TS synchronously on the UI thread via Static Hermes AOT and UIKit views. However, it requires an Apple Silicon Mac and Xcode, adds roughly 30 to 60 MB of Static Hermes and React baseline overhead, and still requires writing the entire 240Hz Apple Pencil and `CAMetalLayer` canvas in native Swift.
- **GPUI ecosystem (`gpui`, `gpui-pre`, `gpui-fast`, `gpui-kit`, `gpui-mobile`)**:
  - `gpui` (`0.3.0`, 2026-12-09) and `gpui-pre` (`0.3.16`, 2026-12-07) include an experimental `gpui_platform_ios` Metal backend, but `src/ios/window.rs` explicitly drops `coalescedTouches`, hardcodes `predicted_position: None`, omits `touchesEstimatedPropertiesUpdated`, and exposes no `altitudeAngle`, `azimuthUnitVector`, `rollAngle`, stylus `UITouchType`, or `UIPencilInteraction`.
  - `gpui-fast` (`0.1.22`, 2026-12-07) adds retained-mode incremental redraw, scroll layers, and native webview composition, but scroll layers and window composition are desktop-only (macOS, Linux, Windows). Its `gpui_ios` crate copies Zed's `window.rs` virtually verbatim with the same dropped Pencil inputs.
  - `gpui-kit` / `gpui-component` (`0.13.0`, 2026-12-07) is desktop-only and explicitly gates platform dependencies away from iOS and Android in `Cargo.toml`.
  - `gpui-mobile` (`itsbalamurali/gpui-mobile`, active on GitHub as of 2026-12-09; stale `0.1.0` on crates.io) exact-pins `gpui-pre =0.3.12` and `wgpu 29.0.4` (incompatible with `gpui-fast` and `gpui 0.3.0`), hardcodes both `force: None` and `predicted_position: None`, omits all Pencil tilt/roll/squeeze/coalesced APIs, lacks iOS VoiceOver, leaves native `UIView` embedding (`IosPlatformView`) incomplete, and requires macOS + XcodeGen.
- **Rune (`anomalyco/rune`)**: Created 2026-10-22 (unpublished pre-release requiring `dev` git pinning and 9 `[patch.crates-io]` overrides). Its `CAMetalLayer` iOS backend reads `UITouch.type`, `force`, `altitudeAngle`, `azimuthAngleInView:`, and `rollAngle`, making it the closest Rust GPU UI to supporting Apple Pencil. However, `uiview.rs` ignores `_event`, dropping `coalescedTouchesForTouch:`, `predictedTouchesForTouch:`, `preciseLocationInView:`, `touchesEstimatedPropertiesUpdated:`, `UIPencilInteraction`, and `UIHoverGestureRecognizer`. It also draws custom GPU chrome rather than native iPadOS views and relies on macOS/Xcode scripts.
- **ZGX (`zeronsh/zgx`, `0.2.1`, 2026-12-05)**: Desktop-only retained-mode Rust GUI targeting Linux, macOS, and Windows with zero iOS or iPadOS support.
- **WaterUI (`water-rs/waterui`, `0.5.2`), Makepad, Dioxus Native (`0.8.0-alpha.4`) / Blitz (`0.3.0-beta.7`), Xilem (`0.5.0`) / Vello (`0.12.1`), Freya**: Either depend on `winit`/`wgpu` (dropping UIKit's 240Hz coalesced, predicted, and late-estimated Pencil pipeline and native iPadOS chrome) or require macOS/Xcode CLIs plus raw UIKit/Metal view bridging anyway.
- **Tauri 2 (`tauri 2.13.0`, 2026-11-28)**: Embedded `WKWebView` instances remain hard-capped at 60 FPS on ProMotion displays (WebKit bug #294338) with no public API to unlock 120Hz. Multi-process WebKit memory undermines the 80 MB budget, and `WKWebView` lacks `touchesEstimatedPropertiesUpdated`, `UIPencilInteraction` (Pencil Pro squeeze and double-tap), and reliable hover `zOffset`. Hosting a native Metal canvas behind a transparent `WKWebView` pays all WebKit memory and 3-way IPC costs while still losing native SwiftUI iPadOS chrome.
- **Apple PencilKit**: Delivers low latency out of the box, but blocks custom brush shaders, custom handwriting smoothing and pressure curves, and live canvas-wide Scribble-to-Erase without post-hoc `PKDrawing` mutation.
- **Pure Swift 6 + SwiftUI/UIKit + Custom Metal**: Achieves the exact same runtime latency, RAM, and native iPadOS feel with zero FFI boundary, making it a clean fallback, but unit-testing SIMD geometry, spline math, and SQLite persistence on Linux is less ergonomic than `cargo test`.

## Decision

Build Notator with a **Rust core (`crates/notator-core`) compiled as a static library with a C ABI (`notator_core.h`), paired with a thin native Swift 6 shell (`ios/`) using SwiftUI for chrome and UIKit + `CAMetalLayer` for the 240Hz/120Hz ink canvas**.

This departs intentionally from the repo standard's `gpui-fast` desktop default because Notator targets iPadOS with Apple Pencil hardware APIs that GPUI does not expose.

Specifically:

1. **Rust owns deterministic math and storage**: One-Euro filtering, late `estimation_id` patching, centripetal Catmull-Rom spline resampling, brush geometry tessellation, zero-ML Scribble-to-Erase, Hold-to-Snap shape fitting, 2D spatial indexing, atomic undo/redo, compact binary stroke compression, and SQLite WAL persistence.
2. **Swift 6 owns iPadOS hardware and chrome**: Direct `UIResponder` 240Hz Apple Pencil capture, `UIPencilInteraction`, `UIHoverGestureRecognizer`, demand-driven 120Hz `CADisplayLink`, 3-layer Metal compositing with a 64 MB LRU tile cache, vector PDF export, and SwiftUI `NavigationSplitView` / floating pills / popovers.
3. **Linux-compatible Metal and SQLite**: Compile MSL ink shaders at runtime via `MTLDevice.makeLibrary(source:options:)` and persist compiled pipelines in an on-device `MTLBinaryArchive` so Linux `xtool` builds need no offline `metal` compiler. Link against the system `libsqlite3` library rather than compiling bundled C SQLite sources for `aarch64-apple-ios`.

## Consequences

- **Positive**: 100% native 240Hz Apple Pencil and 120Hz ProMotion control with zero JS/GC or WebKit overhead, keeping total memory under 80 MB and idle GPU at 0%.
- **Positive**: Authentic iPadOS chrome (`.ultraThinMaterial`, Dynamic Type, VoiceOver, Split View, Stage Manager, native haptics, Pencil Pro squeeze).
- **Positive**: Fast, deterministic `cargo test` and `cargo clippy` runs on Linux covering all ink physics, gesture classifiers, and persistence logic, plus native Linux-to-iOS cross-compilation via `omarchy-apple-dev` and `xtool`.
- **Negative**: Maintaining a C ABI boundary (`notator_core.h` and `NotatorBridge.swift`) adds discipline compared to pure Swift. Any ABI change must update both sides in the same commit.
- **Negative**: First launch incurs a brief one-time MSL shader compilation before pipelines are cached in `MTLBinaryArchive` (subsequent launches take under 2 ms).
- **Negative**: No local iPadOS Simulator exists on Linux, so visual and Simulator proofs run on the linked MacBook Pro or a physical iPad.
