# Architecture

## Overview

Notator splits work cleanly across two layers:

1. **Rust core (`crates/notator-core`)**: Compiles to a native static library (`libnotator_core.a`) for `aarch64-apple-ios` and `aarch64-apple-ios-sim` (and runs natively on Linux/macOS for unit tests). It owns all deterministic ink filtering, spline resampling, brush geometry tessellation, Scribble-to-Erase detection, Hold-to-Snap shape fitting, spatial indexing, undo/redo history, compact binary stroke encoding, and SQLite WAL persistence.
2. **Thin native iPadOS shell (`ios/`)**: A Swift 6 package combining UIKit/Metal for the 240Hz-to-120Hz ink canvas and SwiftUI for iPadOS chrome, library views, popovers, haptics, and vector PDF export. It calls `notator-core` through a C ABI header (`notator_core.h`).

For why this split was selected over other UI frameworks, see [ADR 0001](adr/0001-rust-core-swift-metal.md).

## Code map

### Rust core (`crates/notator-core`)

- `crates/notator-core/include/notator_core.h`: Frozen C ABI header synced into `ios/Sources/CNotatorCore/include/notator_core.h`.
- `crates/notator-core/src/types.rs`: `#[repr(C)]` POD types (`NotatorInputSample`, `NotatorInkVertex`, `NotatorBrushConfig`, `NotatorRect`, `NotatorStrokeUpdateResult`, tool/paper/template enums).
- `crates/notator-core/src/filter.rs`: Adaptive One-Euro position filter, force and altitude EMA smoothing, and in-place late estimation updates keyed by `estimation_id`.
- `crates/notator-core/src/spline.rs`: Centripetal Catmull-Rom spline (`alpha = 0.5`) resampled by arc length (~0.75 pt spacing).
- `crates/notator-core/src/tessellate.rs`: Brush physics and GPU triangle geometry generation (Fountain Pen, Ballpoint, Monoline, Pencil with paper-grain attribute, Highlighter chisel tip, and ephemeral predicted tails).
- `crates/notator-core/src/scribble.rs`: Zero-ML incremental Scribble-to-Erase detector (direction reversals, path-length compactness, and spatial hit verification against committed strokes).
- `crates/notator-core/src/shape.rs`: Sub-0.2ms Hold-to-Snap geometric fitter for lines, arrows, circles, ellipses, rectangles, and triangles.
- `crates/notator-core/src/spatial.rs`: Uniform 2D spatial hash grid (`64 pt` cells) for O(1) eraser hit-testing, precision stroke splitting, lasso selection, Scribble target lookup, and dirty-tile stroke queries.
- `crates/notator-core/src/document.rs`: In-memory page state, atomic command undo/redo stack, and vector stroke export.
- `crates/notator-core/src/codec.rs`: Compact quantized delta stroke codec (`NTR3`, `i16` 0.05 pt deltas, `u8` dynamics, LZ4 compression).
- `crates/notator-core/src/sqlite.rs` and `crates/notator-core/src/storage.rs`: Safe SQLite3 C wrapper and SQLite WAL persistence linked against system `libsqlite3`.
- `crates/notator-core/src/ffi.rs`: Panic-safe (`catch_unwind`), null-checked C ABI entry points over an opaque `NotatorEngine*` handle.

### iPadOS shell (`ios/`)

- `ios/Package.swift` and `ios/xtool.yml`: SwiftPM targets (`CNotatorCore`, `NotatorApp`), linker flags (`-lnotator_core`, `-lsqlite3`), and iPadOS bundle configuration (`CADisableMinimumFrameDurationOnPhone: true`).
- `ios/Sources/CNotatorCore/`: C modulemap and synced `include/notator_core.h`.
- `ios/Sources/NotatorApp/App/`: `NotatorApp.swift` lifecycle entry point, `@MainActor` `NotatorBridge.swift` wrapping the C ABI, and `@Observable` `NotatorStore.swift` application state.
- `ios/Sources/NotatorApp/Models/NotatorModels.swift`: Domain models (`FolderItem`, `TagItem`, `NotebookItem`, `NotebookDetail`, `PageSummary`, `ToolSettings`) matching the `notator_core.h` JSON and POD schemas.
- `ios/Sources/NotatorApp/Theme/NotatorTokens.swift`: Color tokens, paper finishes, adaptive ink swatches, typography styles, and Fluid spring constants.
- `ios/Sources/NotatorApp/Metal/InkShaders.swift`: Runtime-compiled MSL shaders (SDF anti-aliased ink, pencil paper grain, behind-ink highlighter, procedural paper templates, tile blit, scribble wash, hover cursor) persisted in `Library/Caches/notator_shaders.metallib` via `MTLBinaryArchive`.
- `ios/Sources/NotatorApp/Metal/TileCache.swift`: `512x512` LRU Metal tile cache for procedural paper and committed ink. `PDFTextureCache.swift` loads PDF backgrounds on a worker and keeps a base page texture available during zoom.
- `ios/Sources/NotatorApp/Metal/MetalInkRenderer.swift`: 3-layer Metal render encoder and dirty-rect tile rasterizer.
- `ios/Sources/NotatorApp/Metal/InkCanvasView.swift`: `CAMetalLayer`-backed `UIView`, demand-driven 120Hz `CADisplayLink`, 240Hz `UITouch` capture, palm rejection, `UIPencilInteraction`, `UIHoverGestureRecognizer`, and touch gestures.
- `ios/Sources/NotatorApp/Views/`: `RootWorkspaceView.swift`, `LibrarySidebarView.swift`, `LibraryGridView.swift`, `EditorCanvasScreen.swift`, `FloatingTopBar.swift`, `FloatingPenDock.swift`, popovers (`ToolSettingsPopover`, `ColorPalettePopover`, `PageSettingsPopover`), and the Pencil Pro squeeze mini-palette.
- `ios/Sources/NotatorApp/Export/VectorPDFExporter.swift`: Multi-page vector PDF export via `UIGraphicsPDFRenderer`.

### Build scripts (`scripts/`)

- `scripts/build-rust-ios.sh`: Cross-compiles `libnotator_core.a` for iOS targets and syncs `notator_core.h` and the archive into `ios/`.
- `scripts/build-ios.sh`: Invokes `build-rust-ios.sh` and compiles the iPadOS app with `xtool dev build` (Linux) or SwiftPM/Xcode (macOS).
- `scripts/setup-worktree.sh`: Verifies Rust iOS targets, Swift/xtool, and local environment files for new worktrees.

## Data

### 240Hz to 120Hz ink pipeline

1. **Input capture (240Hz)**: `InkCanvasView` filters `.pencil` touches for drawing (or finger touches when Draw with Finger is enabled) and routes finger touches to pan, zoom, and tap undo/redo. On every `touchesBegan` and `touchesMoved`, it drains `event.coalescedTouches(for:)` (recording `x`, `y`, `timestamp`, `force`, `altitudeAngle`, `azimuthUnitVector`, `rollAngle`, and `estimationUpdateIndex`) into binary `NotatorInputSample` structs.
2. **Late estimation patch**: When Bluetooth force or tilt packets arrive 1 to 2 frames late via `touchesEstimatedPropertiesUpdated(_:)`, `NotatorBridge` passes the updated values by `estimation_id` to Rust. `filter.rs` patches the stored point in place, re-tessellates only the affected segment window, and returns a tight `NotatorRect` dirty region.
3. **Ephemeral prediction**: `event.predictedTouches(for:)` are tessellated into a separate ephemeral buffer in Rust and discarded every frame before the next real sample arrives.
4. **3-layer Metal compositing (120Hz ProMotion)**: `CAMetalLayer` runs with `presentsWithTransaction = false`, `framebufferOnly = true`, and two drawables in the default display loop. The optional iPadOS 18+ `UIUpdateLink` mode uses three drawables so it can prefetch while a frame awaits presentation. `CADisplayLink` requests `80` to `120 Hz` (preferred `120 Hz`) only while drawing, scrolling, or animating, and pauses (`isPaused = true`) immediately on idle for 0% GPU usage.
   - **Layer 1 (Committed Tile Cache)**: Procedural paper and ink use `512x512` tiles. The active page caches paper and committed highlights together, then draws the live marker beneath cached pen and pencil ink. The renderer uses flattened paper during zoom gestures and when both layers would exceed the visible tile budget. On oversized views it restores overlapping ink over a live marker. PDF backgrounds use a cached page texture, with extra detail requested once the camera settles. Ink edits invalidate only the affected ink and highlighter tiles.
   - **Layer 2 (Active Stroke Layer)**: Incremental vertices for the in-progress stroke. Highlighters render in a dedicated behind-ink pass with max-alpha or multiply blending so overlapping strokes do not darken.
   - **Layer 3 (Ephemeral Overlay)**: Predicted tail geometry, muted terracotta Scribble-to-Erase wash (`#D97757` at 35%), and the 120Hz hover nib cursor.

### Storage and memory budget

- **Database**: Local SQLite in WAL mode stored at `Application Support/Notator/notator.sqlite`. Tables hold `notebooks`, `folders`, `tags`, `notebook_tags`, `pages`, and `page_strokes_blob`.
- **Stroke encoding**: Positions quantize to `i16` fixed-point deltas (`0.05 pt` precision) with `u8` dynamics and compact lossless compression, averaging `5` to `15 KB` per dense handwritten page.
- **Memory budget**: Decoded strokes are cached around the active page. On frame start and PDF texture installation the renderer gives page tiles up to 48 MiB of a shared 72 MiB allowance after accounting for resident PDF textures. PDF base and detail textures have separate 36 MiB and 12 MiB caps. Both caches evict textures on memory warnings.

## External services

None. Notator is local-first with no backend API, analytics SDK, or background OCR/AI service.
