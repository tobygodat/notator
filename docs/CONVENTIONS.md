# Conventions

## Run, test, deploy

Prefix Cargo commands with `export PATH="$HOME/.cargo/bin:$PATH"` in non-login shells.

- **Rust tests**: `cargo test --workspace`
- **Rust lint**: `cargo clippy --workspace --all-targets -- -D warnings`
- **Rust iOS static library**: `./scripts/build-rust-ios.sh` (builds `libnotator_core.a` for `aarch64-apple-ios` and optionally `aarch64-apple-ios-sim`, syncs `notator_core.h` to `ios/Sources/CNotatorCore/include/notator_core.h`, and copies the archive to `ios/Vendor/`).
- **Full iPadOS build**: `./scripts/build-ios.sh` (runs `./scripts/build-rust-ios.sh` followed by `xtool dev build` on Linux or SwiftPM/Xcode on macOS).
- **Worktree bootstrap**: `./scripts/setup-worktree.sh` checks Rust iOS targets, Swift, `xtool`, and copies `.env.example` to `.env` if present.
- **Deploy to iPad**: Register the iPad UDID on Apple Developer for local `xtool` or over-the-air Tailscale installs, or upload to TestFlight with `xtool` without UDID registration. Run iPad Simulator checks via the linked MacBook Pro.

## Layout and naming

- **Rust (`crates/notator-core`)**: Standard `snake_case` modules, functions, and fields; `PascalCase` types and enum variants. Keep one responsibility per module (`types.rs`, `filter.rs`, `spline.rs`, `tessellate.rs`, `scribble.rs`, `shape.rs`, `spatial.rs`, `codec.rs`, `sqlite.rs`, `storage.rs`, `document.rs`, `ffi.rs`).
- **C ABI (`notator_core.h`)**: Prefix all exported types and enums with `Notator` (`NotatorEngine`, `NotatorInputSample`, `NotatorInkVertex`, `NotatorRect`) and all exported functions with `notator_` (`notator_engine_new`, `notator_stroke_begin`, `notator_string_free`).
- **Swift 6 (`ios/Sources/NotatorApp`)**: Standard Swift API Design Guidelines (`PascalCase` types, `camelCase` members). Enable Swift 6 strict concurrency. Annotate UI, canvas, and bridge controllers with `@MainActor`. Group files by layer (`App/`, `Models/`, `Theme/`, `Metal/`, `Views/`, `Export/`).
- **Generated binaries**: Never commit `ios/Vendor/*.a`, `.xcframework`, `.ipa`, or `.metallib` artifacts.

## FFI safety and zero-alloc hot path

- Mark every FFI data struct `#[repr(C)]` with explicit padding so Rust and C layouts match identically across x86_64 and arm64.
- Wrap every `extern "C"` function body in `std::panic::catch_unwind` so a Rust panic never unwinds across the FFI boundary.
- Check every incoming pointer for null before dereferencing and validate buffer lengths before constructing slices.
- Pair every heap allocation returned across FFI with an explicit Rust free function (for example `notator_string_free`). Never call `free()` from Swift on Rust-allocated memory.
- Keep the 240Hz touch and 120Hz render path strictly binary POD structs over preallocated scratch buffers. Never allocate per-sample heap memory, serialize JSON, format strings, or run blocking SQLite I/O inside `touchesBegan`, `touchesMoved`, `touchesEstimatedPropertiesUpdated`, or the Metal draw callback.
- Use JSON strings across FFI only for cold-path library metadata CRUD (notebooks, folders, tags, page lists).
- Keep `crates/notator-core/include/notator_core.h`, `ios/Sources/CNotatorCore/include/notator_core.h`, and `ios/Sources/NotatorApp/App/NotatorBridge.swift` synchronized in the same commit whenever the ABI changes.

## Errors

- **Rust internal code**: Return typed `Result<T, NotatorError>` values. Never call `unwrap()` or `expect()` on runtime or FFI inputs.
- **C ABI boundary**: Return `bool` (`false` on failure) or `NULL` pointers for fallible operations and constructors, recording diagnostic text retrievable via `notator_last_error()`.
- **Swift shell**: Check `bool`/optional results from `NotatorBridge`, inspect `lastError()` when needed, and surface recoverable storage or export failures to the user without crashing the canvas.

## Tests

- **Rust unit and integration tests**: Place unit tests in `#[cfg(test)] mod tests` inside each module in `crates/notator-core/src/`, and place cross-module integration or C ABI smoke tests in `crates/notator-core/tests/`.
- **Required core coverage**: One-Euro filter responsiveness, late estimation patching, Catmull-Rom spline resampling, all brush tessellators, Scribble-to-Erase true positives and zero false positives on letters (`m`, `w`, `z`), Hold-to-Snap recognition for all 6 shapes, spatial grid queries and precision eraser stroke splitting, compact binary codec roundtrip (under 15 KB per dense page), SQLite WAL persistence, atomic undo/redo, and C ABI roundtrips.
- **Swift and UI verification**: Keep pure Swift logic testable via `swift test` where possible, and prove visual layout, Light/Dark appearance, multitasking, and Apple Pencil/touch flows on iPad Simulator or physical hardware.
