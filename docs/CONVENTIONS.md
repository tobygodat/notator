# Conventions

Commands are in `AGENTS.md`. Setup and TestFlight steps are in the README.

## FFI safety and zero-alloc hot path

- Mark every FFI data struct `#[repr(C)]` with explicit padding so Rust and C layouts match across x86_64 and arm64.
- Wrap every `extern "C"` function body in `std::panic::catch_unwind` so a Rust panic never unwinds across the FFI boundary.
- Check every incoming pointer for null and validate buffer lengths before constructing slices.
- Pair every heap allocation returned across FFI with an explicit Rust free function, such as `notator_string_free`. Never call `free()` from Swift on Rust-allocated memory.
- Keep the 240Hz touch and 120Hz render path to POD structs over preallocated scratch buffers. Never allocate per sample, serialize JSON, format strings or run blocking SQLite I/O inside `touchesBegan`, `touchesMoved`, `touchesEstimatedPropertiesUpdated` or the Metal draw callback.
- Use JSON across FFI only for cold-path library metadata.

## Errors

- **Rust**: Return typed `Result<T, NotatorError>` values. Never call `unwrap()` or `expect()` on runtime or FFI inputs.
- **C ABI**: Return `false` or `NULL` on failure and record the reason for `notator_last_error()`.
- **Swift**: Show recoverable storage or export failures to the user without crashing the canvas.

## Tests

- Scribble-to-Erase needs zero false positives on letters such as `m`, `w` and `z`, as well as its true positives.
- A dense page must stay under 15 KB in the binary codec.
- Prove layout, appearance, multitasking and Pencil or touch flows on the iPad Simulator.
