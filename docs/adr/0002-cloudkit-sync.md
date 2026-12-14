# 0002. Local durability and CloudKit CKSyncEngine synchronization

Status: Accepted, 2026-12-13

## Context

Notator is local-first (`docs/ARCHITECTURE.md`) with a Rust ink/storage core (`crates/notator-core`) and a thin native Swift 6 shell (`ios/`). Before distributing builds to external TestFlight and App Store users who write real long-form notes, two requirements must be met without regressing the 240Hz Apple Pencil path, the 80 MB memory budget, or the 0% idle GPU/CPU principle:

1. **Local durability across updates, backgrounding, and multi-window sessions:**
   - Schema upgrades need formal `PRAGMA user_version` migrations with automatic pre-migration snapshots rather than ad-hoc column checks.
   - Background flushes need `UIApplication.beginBackgroundTask` protection and `PRAGMA wal_checkpoint(TRUNCATE)` so iOS suspension and device backups always see a clean SQLite file.
   - Imported PDFs in `Application Support/Notator/PDFs/` need reference-counted orphan cleanup on notebook/page deletion and startup.
   - Multiple iPadOS scenes (`UIApplicationSupportsMultipleScenes: true`) need a shared coordinator so windows stay consistent and never race on saves, checkpoints, or backup restores.
   - Save errors (e.g., disk full) need visible user feedback, and users need a self-contained `.notatorbackup` export/restore escape hatch.
2. **Cross-device sync with zero backend ops:**
   - Notes, folders, tags, pages, imported PDFs, and per-notebook Scratch Paper need to survive uninstall/reinstall and sync across a user’s Apple devices without running servers or requiring custom accounts.

## Decision

Adopt a phased two-layer durability and sync architecture targeting iOS 17+ **CloudKit Private Database (`CKSyncEngine`)**, with deterministic sync state owned by Rust and CloudKit transport owned by Swift:

1. **Phase 1 — Local durability & multi-window coordination (ship first):**
   - Formal `PRAGMA user_version` migrations in `crates/notator-core/src/storage.rs` with automatic pre-migration WAL checkpoint and backup snapshots in `Backups/pre-v<N>.sqlite` (retaining the latest 2).
   - Expose `notator_storage_checkpoint` (`PRAGMA wal_checkpoint(TRUNCATE)`) and `notator_pdf_referenced_assets_json` across the C ABI (`notator_core.h` / `NotatorBridge.swift`).
   - Add a shared `@MainActor` `NotatorLibraryCoordinator` so multiple iPadOS windows coordinate library reloads, active-page reloads after sibling saves, background `beginBackgroundTask` flush + WAL checkpoint, PDF orphan GC, and atomic backup export/restore.
   - Add `PDFDocumentStore.pruneUnreferencedAssets(keeping:)` invoked on startup and notebook/page deletions.
   - Add a checksummed, zlib-compressed `.notatorbackup` library export/import flow in the Library sidebar footer, plus non-intrusive visible save-error UI and an `--external` option in `scripts/build-testflight.sh`.

2. **Phase 2 — Rust sync state machine (`PRAGMA user_version = 2`):**
   - Replace timestamp/sequence IDs with OS CSPRNG-backed UUIDv4 identifiers for new entities.
   - Add soft-delete tombstones (`is_deleted`, `deleted_at`), dirty flags (`sync_dirty`), `local_revision`, `sync_base_hash`, `ck_system_fields`, and LexoRank `order_rank` on `pages` so inserting or deleting a page mutates only one row.
   - Add `sync_state`, `pdf_assets`, and `sync_deferred` tables (parking out-of-order children until their parent arrives while keeping `PRAGMA foreign_keys = ON`).
   - Resolve concurrent offline ink edits on the same page via **Zero-Loss Conflict Copy** (insert a sibling page with local strokes next to the server page so handwriting is never dropped and the `NTR3` codec remains unchanged). Resolve delete-vs-edit conflicts in favor of unsynced local edits.

3. **Phase 3 — Swift `CKSyncEngine` transport & assets:**
   - Use CloudKit container `iCloud.com.tobygodat.notator`, Private Database, and custom zone `NotatorLibrary` with record types `Folder`, `Tag`, `Notebook`, `NotebookTag`, `Page`, `PDFAsset`, and `ScratchSheet`.
   - Store `NTR3` page blobs inline when `<= 256 KB` and spill to `CKAsset` above `256 KB`.
   - Content-address imported PDFs by SHA-256 (`pdf_<sha256_hex>`) as immutable `PDFAsset` `CKAsset`s with eager metadata sync and lazy/on-demand binary download.
   - Sync per-notebook Scratch Paper as a 1:1 `ScratchSheet` record keyed by `notebookId` (continuing to exclude it from vector PDF exports).
   - Mirror `ToolSettings` and `dockEdge` across devices via `NSUbiquitousKeyValueStore`, keeping per-notebook scroll/zoom positions local.
   - Suppress untouched auto-created blank `"Untitled Note"` documents until edited so fresh installs don’t create duplicate blank notes when pulling an existing library.

## Consequences

- **Positive:** Zero backend infrastructure, zero custom auth UI, storage counts against each user’s own iCloud quota, and `CKSyncEngine` silent pushes keep idle CPU/GPU at 0%.
- **Positive:** All migration, tombstone, out-of-order apply, and conflict-copy logic stays in pure Rust and is exhaustively testable under `cargo test --workspace` on Linux and macOS.
- **Positive:** Multi-window iPadOS Stage Manager / Split View scenes remain enabled and safe across saves, checkpoints, and restores.
- **Negative:** CloudKit builds require iCloud/CloudKit + Push entitlements synced across both `ios/project.yml` (macOS/TestFlight) and `ios/Package.swift` / `ios/xtool.yml` (Linux), plus one-time CloudKit Console schema deployment to Production.
- **Negative:** Conflict Copy can produce a duplicate sibling page when two devices edit the same page offline; stroke-level CRDT union merge remains a clean future upgrade on the same `CKSyncEngine` layer.
