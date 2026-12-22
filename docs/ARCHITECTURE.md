# Architecture

Rust (`crates/notator-core`) owns ink math, undo history, storage and sync state. Swift (`ios/`) owns Pencil input, Metal rendering, UI, export and CloudKit transport. They meet at the C ABI in `notator_core.h`. [ADR 0001](adr/0001-rust-core-swift-metal.md) explains the split.

This file records constraints and reasons that the code doesn't make obvious.

## Ink

- Samples reach Rust in page coordinates with the zoom captured at contact. The filter measures speed, turns and lift hooks in screen points, so strokes store their capture scale to reopen and export with the same shape.
- Predicted samples never enter saved ink.
- Display links pause at idle. If both vertex arenas are busy, the next tick retries the latest state and pending commit.
- A Metal frame slot may copy only the changed tail of live ink. Unknown revisions, new strokes, buffer replacement and writes over the prefix require a full upload.
- The live highlighter is composited once beneath ink, so overlaps don't darken.

### Graphite Pencil

- New strokes store softness in the existing pressure response field and the tilt switch in tilt sensitivity. Earlier strokes use their saved values with the new renderer.
- While shading at a low angle, Scribble-to-Erase and Hold-to-Snap are suppressed.
- Paper grain follows page coordinates. Vector PDF export uses one mean opacity per stroke and no grain.

### Layer Eraser

The eraser tests its path against the original stroke centerlines, including strokes already cut in this gesture. Each interval cuts only the topmost stroke, with pen and pencil above highlighter. One swipe can therefore erase separate marks without cutting newly exposed ink on a return pass.

### Paper on imported PDFs

Light papers multiply with the PDF. Charcoal inverts it and uses screen blending. Thumbnails and vector export must use the same blend order as the Metal compositor. Paper changes never touch source PDFs, page sizes or stroke blobs.

## Storage

- Ink is stored in `pages.strokes_blob`. `right_margin_pt` widens the sheet and exported page while keeping the source PDF at its original scale.
- Each notebook's Scratch Paper uses a separate SQLite database and undo history. Document export excludes it.
- `NTR3` uses 0.05 pt position deltas and LZ4. Bits 0–2 of the per-stroke flags describe changing telemetry. Bits 3–7 store capture density in quarter steps above 1×. Legacy strokes decode as 1×.
- An optional `PEN2` suffix after the roll stream stores one bit per stroke, low bit first. Only flagged strokes use the new nib and screen-space dynamics. Older readers ignore this suffix and discard it if they rewrite the page.
- Page tiles and PDF textures share a 72 MiB allowance. Tiles get up to 48 MiB of it after resident PDF textures are counted.

## iCloud sync

Notes sync across a user's Apple devices through their private CloudKit database. There are no polling timers, and remote batches that arrive mid-stroke wait until lift. [ADR 0002](adr/0002-cloudkit-sync.md) covers conflicts, record types and phases.

## Agent sharing

[Agent sharing](AGENT_SHARING.md) is a foreground, opt-in WebSocket connection to a bridge the user runs. These are its security boundaries:

- Each conversation gets its own session key and a separate one-use iPad credential. No library database, page IDs or original PDF files go to the bridge.
- Automatic setup runs MCP over stdio. Its temporary Tailscale Serve route carries only the iPad WebSocket.
- When a resumable connection drops, the bridge clears the image, rejects pending ink and allows five minutes to reconnect. The one-hour deadline and drawing permission don't change.
- The optional cloud gateway sits behind Tailscale Funnel. It pins the Executor app's P-256 public key, checks each signed body within one minute of its timestamp and rejects reused nonces. Only this gateway may sit behind Funnel.
- Neither sessions nor images are written to the Executor app's SQL. The watcher's durable input holds only an AES-GCM wrapped session. Chat and service histories may retain tool data.
- The browser extension carries only the handshake, heartbeat and check numbers. It has no MCP read or drawing credential.
- The iPad validates agent paths against the current page and revision. Rust validates the whole batch before allocating stroke IDs and commits it as one undo step.
- No sharing work runs in the Metal draw callback.
