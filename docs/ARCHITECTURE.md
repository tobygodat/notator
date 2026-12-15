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
- `crates/notator-core/src/tessellate.rs`: Brush physics and GPU triangle geometry generation (Fountain Pen, Ballpoint, Monoline, Pencil with elliptical graphite contact, Highlighter chisel tip, and ephemeral predicted tails).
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

1. The canvas and Writing Strip send coalesced Pencil samples to Rust in page coordinates. Both capture the zoom at contact. The filter measures speed, turn thresholds and lift hooks in screen points. A confirmed turn has two consistent steps on each side. The final smoothing adjustment touches at most five points before endpoint correction.
2. Late Pencil updates replace pressure and tilt by estimation ID. The renderer rebuilds the affected segment window.
3. Both canvases keep predictions out of saved ink. On a steady run, one missing prediction can extend the preview by up to 2.2 screen points.
4. On iPadOS 18 and later the main canvas defaults to `UIUpdateLink` with three drawables for prefetching. Other devices default to `CAMetalDisplayLink` with two drawables. Explicit choices take precedence when supported. Launch overrides take priority over saved choices without changing them. Both `--input-mode=metal` and the legacy `--input-mode=default` select Metal. Display links pause at idle. If both vertex arenas are busy, the next tick retries the latest state and pending commit.
   - **Layer 1 (Committed Tile Cache)**: Procedural paper and ink use `512x512` tiles. The active page caches paper and committed highlights together, then draws the live marker beneath cached pen and pencil ink. The renderer uses flattened paper during zoom gestures and when both layers would exceed the visible tile budget. On oversized views it restores overlapping ink over a live marker. PDF backgrounds use a cached page texture, with extra detail requested once the camera settles. Ink edits invalidate only the affected ink and highlighter tiles.
   - **Layer 2 (Active Stroke Layer)**: Incremental vertices for the in-progress stroke. The live highlighter reuses the 512×512 accumulation texture after tile rendering. Active and predicted geometry share a max-blend pass cropped to the visible stroke. The renderer composites the result once beneath ink, using multiply on light paper and PDFs. The Rust mesh uses flat ends and round joins. Each exported marker is a single vector path.
   - **Layer 3 (Ephemeral Overlay)**: Predicted tail geometry, muted terracotta Scribble-to-Erase wash (`#D97757` at 35%), and the 120Hz hover nib cursor.

### Pencil latency recordings

The report identifies the installed bundle version in `appBuild` when available. Each recorded frame pairs the latest physical Pencil sample with the drawable's presentation time. Predictions never advance that timestamp. First contact starts at the earliest sample. If Metal skips that drawable or submission fails, the recorder follows the same stroke to its next displayed ink frame. It keeps the original failure count and leaves contacts with missing callbacks unresolved.

The optional `pipeline` section reports sample to touch handler entry, handler entry to submission, drawable waits, commit to GPU start, GPU execution and GPU end to presentation. When a frame spans several deliveries the recorder pairs the newest physical timestamp with its first arrival. `continuousUnderTarget` and `continuousUnder8_33Ms` count continuous frames strictly below 16.67 and 8.33 ms respectively. Divide by `continuousHandwritingFrames` to include skipped and missing attempts. Reject truncated runs when evaluating a target. Commit time is sampled just before submission. Only frames with ordered GPU and presentation timestamps contribute to the three GPU intervals. The canvas requests immediate presentation and low-latency event dispatch on wake and updates both preferences when camera motion changes. The recorder counts updates where UIKit reads each flag back as enabled separately from callbacks actually delivered.

### Pen preview

The Xcode project enables `NOTATOR_PEN_PREVIEW` independently of the Swift package’s `NOTATOR_LOCAL_ONLY` setting. Its UIKit entry point observes movement before view dispatch and passes each window’s activation state to the SwiftUI workspace. Production builds retain CloudKit. The preview runs only on the iPad main canvas with UIUpdateLink and Pen. Switching to Metal disables it. The normal view receives every event and remains responsible for the full mesh, undo, prediction and persistence.

The view-bound link prepares a small transparent Metal layer in `afterUpdateScheduled`, before event dispatch in the same update. Three slots each own a vertex buffer and shared event. Only GPU completion makes a slot reusable. Movement releases the draw immediately. Dispatch completion releases empty draws if no movement arrives. A 12 ms watchdog bounds the wait if dispatch is interrupted. Preparation can start more than 5 ms before Pencil delivery. Keep one drawable prefetched between strokes. A miss falls back to the canvas without waiting or retrying. Camera motion, ruler use, snapping, tool changes, unavailable resources and crossing the layer boundary fall back to the canvas.

The application reads the active Pencil touch before view dispatch. The view processes the entire coalesced batch after the preview releases its draw. Only the previous batches inform the early forecast. The first six vertices connect measured positions using the previous width and color. With Reduce Latency enabled, the next six can extend the tip by up to 4.5 screen points, fading to 55% opacity. Consistent changes in heading steer the forecast along arcs. Pressure drops, repeated reversals, braking, stale samples and the paper boundary constrain the extension. Only the preview buffer receives those vertices. The canvas retains its own UIKit prediction and pressure corrections.

For a matching sample the recorder uses the preview drawable's presentation time. Other samples use the canvas. This is a proxy for tip feedback. The preview releases an already submitted command so its submission timestamp marks the release. The recorder pairs the callback with the confirmed sample in either order.

The same batch can also receive a regular canvas presentation until a newer sample or stroke supersedes it. `pipeline.previewComparison` counts paired and single-surface outcomes separately. A canvas success never replaces a missing preview in the original series. GPU intervals always refer to the canvas. Neither callback proves optical scanout or visibility after a layer is hidden on lift.

`pipeline.previewDispatch` counts preview presentations and strict sub-8.33 and sub-16.67 ms hits, extensions and maximum length. Busy slots and unavailable drawables or commands count preparation attempts. Hidden and out-of-bounds layers count confirmations. The separate `pipeline.previewArrivals` counts contacts with a matching prepared draw at confirmation. It groups arrival times relative to preparation into under 4 ms, 4 to under 12 ms, and expired. The released count in the middle group measures draws that would have missed the previous timeout. Release does not imply presentation. These diagnostic counts can overlap. Use the full continuous attempt denominator for the latency target.

During a recording a bounded buffer keeps physical positions in memory. At finalization, it interpolates the same stroke at the actual preview presentation time using neighboring samples no more than 10 ms apart. The paired screen-point distributions `previewRawGapPt` and `previewTipErrorPt` include zero-length forecasts and omit unbracketed times. `previewWorseByOverOnePt` counts regressions in that subset. Only aggregate distances are exported. See the [Pen replay](../ios/Tests/PenTipReplay/README.md) for spatial error and limitations.

The separate [presentation timing probe](../ios/Tests/PresentationProbe/README.md) tests the next refresh with synthetic input. Its measurements stay out of the Pencil report.

In private build 2612.14.36 on iPad14,5, continuous medians were 16.34 ms on loops and 16.39 ms on handwriting. The latter recorded 698 frames under 16.67 ms out of 1,214 continuous attempts, including 44 skipped and 25 missing presentations. Its 95th percentile was 25.14 ms and median first contact took 28.28 ms. The prior standard canvas on .21 measured 24.39 ms. These measurements apply to the device prototype. The TestFlight integration needs a fresh hardware recording before reporting its latency.

### Pen

On two aligned steps the filter releases some lag along the direction of motion. The correction stays within the measured displacement, feeds back into the filter at stops and leaves transverse stabilization in place. Raw input bypasses it. Fountain, Ballpoint and Brush use the saved capture scale for velocity, width smoothing and tapers. Fountain smooths pressure before projecting a rolled elliptical nib onto each edge, corner and cap. PDF paths use the projected width.

At lift, the core rebuilds from the earliest endpoint correction and applies the exit taper. Trimming the beginning still requires a full rebuild. Each Metal frame slot holds a revision for live ink at buffer offset zero. Rust tracks the first changed vertex over the last 16 revisions, so alternate slots can copy just the changed tail. Unknown revisions, new strokes, buffer replacement and writes over the prefix require a full upload. Live ink can grow each slot to 2 MiB. Larger uploads use temporary buffers.

### Graphite Pencil

Rust maps pressure to tone and a smaller width change. Below 52° altitude the nib progressively stretches along the barrel azimuth. With Tilt to Shade enabled, a majority of the last 12 contacts below 35° suppresses Scribble-to-Erase and Hold-to-Snap. New Pencil strokes store softness in the existing pressure response field and the tilt switch in tilt sensitivity. Earlier Pencil strokes use their saved values with the new renderer. Stroke Smoothing still switches filtering off.

Each six-vertex Pencil quad carries a swept unit disc in nib coordinates. Metal integrates the contact profile over the segment, then converts the graphite deposit to opacity. This keeps corners smooth, lets repeated passes darken the paper, and lets predictions continue without a second cap. Paper grain follows page coordinates and fades at low resolution. Core Graphics previews use the projected outline. Vector PDF export uses projected widths and a single mean opacity per stroke without raster grain.

### Layer Eraser

The Rust core tests the eraser path against the original stroke centerlines, including any already cut during this gesture. Each interval along the path targets the topmost stroke in page order, with pen and pencil above highlighter. Fragments keep their original position in that order until lift. This lets a single swipe erase separate marks without cutting through exposed ink on a return pass. Layer uses the same splitting, cancellation, save and undo paths as Precision.

### Paper on imported PDFs

The Metal compositor samples the paper pattern in page coordinates for the base PDF texture, zoomed detail and extra margin. Pure blank paper uses the original texture directly. Other light surfaces multiply the PDF by the paper. Charcoal inverts the PDF and uses screen blending. Thumbnails and vector export use the same blend order before adding highlights and ink.

A single SQLite update applies paper changes to a notebook. Omitted fields keep their per-page values. The operation leaves source assets, page sizes and stroke blobs intact.

### Storage and memory budget

- SQLite stores ink in `pages.strokes_blob`. The additive `right_margin_pt` column widens the sheet and exported page while keeping the source PDF at its original scale.
- Each notebook’s Scratch Paper uses a separate SQLite database and undo history. Document export excludes it. Personal pen setup keeps trials in memory and saves only the chosen response and previous settings.
- `NTR3` uses 0.05 pt position deltas and LZ4. Bits 0–2 of the per-stroke flags describe changing telemetry. Bits 3–7 store capture density in quarter steps above 1× for consistent curve sampling at reopen and export. Legacy strokes decode as 1×.
- An optional `PEN2` suffix after the roll stream stores one bit per stroke, low bit first. Only flagged strokes use the new nib and screen-space dynamics. Older readers ignore this suffix and discard it if they rewrite the page.
- **Memory budget**: Decoded strokes are cached around the active page. On frame start and PDF texture installation the renderer gives page tiles up to 48 MiB of a shared 72 MiB allowance after accounting for resident PDF textures. PDF base and detail textures have separate 36 MiB and 12 MiB caps. Both caches evict textures on memory warnings.

## External services

Notator runs locally by default. [Agent sharing](AGENT_SHARING.md) is a foreground, opt-in WebSocket connection to a user-run bridge. Automatic setup runs MCP over stdio and opens a temporary private Tailscale Serve route for the iPad WebSocket only. A separate manual mode exposes MCP over HTTP for development or HTTP clients. Each conversation gets an independent capability and a separate one-use iPad credential. No library database, page IDs or original PDF files go to the bridge.

The iPad supplies a separate random resume credential on first connection. When a resumable connection drops, the bridge clears the current image, rejects pending ink, and allows five minutes to reconnect without changing the original one-hour deadline or drawing permission. Stop Sharing and normal closure end the session. A reconnect replaces any stale socket. Old clients without a resume credential still disconnect immediately.

The optional Executor app calls a dedicated Mac gateway through Tailscale Funnel. The private app stores a P-256 signing key in its own SQL database. The gateway pins the public key, verifies the signed request body within one minute of its timestamp and rejects reused nonces in memory. It forwards tool calls to an embedded bridge. Only the signed gateway listens behind Funnel. The iPad connects via a separate temporary tailnet-only route. A read sends an image through Executor to the chat. Neither the session nor its images are written to app SQL. Chat and service histories may retain tool data.

The optional Notator Tutor extension uses activeTab and scripting to link a single document in Aside. The cloud gateway binds a separate notification socket to 127.0.0.1:8789 and restricts its origin to the extension ID. The tab and gateway exchange separate nonce-bound digests of the pairing fragment. The socket carries only the handshake, heartbeat and future check numbers. The extension verifies the URL and document before inserting a fixed request into the composer. It has no MCP read or drawing credential.

`AgentShare` invalidates drawing revisions on edits. The existing save handoff coalesces updates. `notator_snapshot_new` retains immutable committed point buffers for the current page. `AnswerRenderer` draws paper or a single PDF background and simplified ink off the main actor. A generation check discards superseded renders. The bridge retains only the latest image. A Check Answer event is separate from ordinary updates.

Check Answer temporarily places a one-finger or Pencil drag surface above the canvas. The overlay converts the active page frame into its local coordinates, clips the selection, and requests a crop in page points. Rendering uses the crop as the bitmap viewport, including for PDFs. The iPad keeps the crop with its drawing revision and maps normalized reply coordinates into that rectangle. Subsequent edits return to full-page sharing.

When a host subscribes, the optional Executor watcher uses a background workflow to long-poll the signed gateway. Its durable input contains an AES-GCM wrapped session. Each of up to 200 waits lasts at most 25 seconds. Disconnect, expiration or a terminal bridge error ends the workflow. Only the pairing channel (a digest of the session) and increasing check number are emitted. The stable event ID combines both. The host must route events and resume the paired conversation.

Agent paths are validated against the current revision and page on the iPad. Rust bounds and validates the complete batch before allocating stroke IDs, reuses the document’s AddStrokes undo command and returns a dirty rectangle. The normal asynchronous save pipeline persists the edit. No sharing work runs in the Metal draw callback.
