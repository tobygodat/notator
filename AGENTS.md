# Notator

An iPadOS Apple Pencil note-taking app built with a Rust ink and storage core and a native Swift 6, SwiftUI, UIKit, and Metal shell.

- Linear: [Notator](https://linear.app/tobygodat/project/notator-ba922772d2da), team `TOB`. Planned and multi-session work starts from an issue there.
- Notion: `eudaimonia/projects/notator` (pending MCP or CLI connection).

## Read first

1. The Linear issue for this task, if one exists.
2. `docs/ARCHITECTURE.md` for module ownership, data flow, and storage.
3. `docs/CONVENTIONS.md` before adding a file, FFI function, or test.
4. `PRODUCT.md` and `DESIGN.md` before changing anything a user sees.
5. `docs/adr/0001-rust-core-swift-metal.md` before proposing stack or renderer changes.

## Before asking to merge

Ensure `~/.cargo/bin` is on `PATH` when running Cargo from non-login shells.

- `cargo test --workspace`
- `cargo clippy --workspace --all-targets -- -D warnings`
- `./scripts/build-rust-ios.sh`
- `./scripts/build-ios.sh`
- Use `./scripts/test-ink-simulator.py` for ink reproduction. Use Simulator for device QA unless Toby explicitly requests a physical iPad for the current run. Never fall back to a connected iPad.
- Prove visible or input changes on the iPad Simulator and attach screenshots to the PR:
  - Open the library sidebar, create a note, rename it inline, and verify the thumbnail updates in grid view.
  - Draw with Pen, Pencil, and Highlighter in both Light (Warm Parchment) and Dark (Warm Charcoal) appearances, then verify 2-finger tap Undo and 3-finger tap Redo.
  - Trigger Scribble-to-Erase over existing ink and Hold-to-Snap on a drawn shape, and confirm each commits as one undo step.
  - Export a multi-page note to PDF and confirm vector strokes render cleanly at zoom.

## Rules

- Ship each TestFlight release to all existing internal and external groups using the README workflow. Only report it shipped once `node scripts/testflight.mjs verify VERSION BUILD` confirms approval and tester coverage.
- Keep `AGENTS.md` under 80 lines. Move explanations, architecture details, and visual tokens to their owning files.
- Never commit compiled static libraries (`ios/Vendor/*.a`), `.xcframework` bundles, `.ipa` files, or `.metallib` caches.
- Linux has no offline `metal` compiler. Keep MSL shaders runtime-compiled via `MTLDevice.makeLibrary(source:options:)` and cached in an `MTLBinaryArchive`.
- Link against the system `libsqlite3` library rather than compiling bundled C SQLite sources for `aarch64-apple-ios`.
- Keep `crates/notator-core/include/notator_core.h`, `ios/Sources/CNotatorCore/include/notator_core.h`, and `ios/Sources/NotatorApp/App/NotatorBridge.swift` in sync in the same change.
- Pause `CADisplayLink` whenever the user is not drawing, scrolling, or animating so idle GPU usage stays at 0%.
- Keep the 240Hz touch path free of heap allocations, JSON serialization, and blocking I/O.
