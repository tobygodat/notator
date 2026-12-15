use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::sqlite::SqliteDb;
use crate::sync::{rank_after, rank_from_index};
use crate::types::{NotatorPaperSurface, NotatorPaperTemplate};

pub const DEFAULT_PAGE_WIDTH_PT: f32 = 612.0;
pub const DEFAULT_PAGE_HEIGHT_PT: f32 = 792.0;
pub const CURRENT_SCHEMA_VERSION: i64 = 2;
const MAX_PRE_MIGRATION_BACKUPS: usize = 2;

static ID_SEQ: AtomicU64 = AtomicU64::new(1);

pub(crate) fn now_unix_sec() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs() as i64)
}

pub(crate) fn now_unix_ms() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_millis())
}

fn read_user_version(db: &SqliteDb) -> Result<i64, String> {
    let mut stmt = db.prepare("PRAGMA user_version;")?;
    if stmt.step()? {
        Ok(stmt.col_i64(0))
    } else {
        Ok(0)
    }
}

fn has_existing_schema(db: &SqliteDb) -> Result<bool, String> {
    let mut stmt = db.prepare(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'pages' LIMIT 1;",
    )?;
    stmt.step()
}

fn checkpoint_wal_on_db(db: &SqliteDb) -> Result<(), String> {
    let mut stmt = db.prepare("PRAGMA wal_checkpoint(TRUNCATE);")?;
    while stmt.step()? {
        let busy = stmt.col_i64(0);
        let log = stmt.col_i64(1);
        let checkpointed = stmt.col_i64(2);
        // SQLite returns (-1, -1, -1) for non-WAL / :memory: databases; otherwise busy == 0
        // and checkpointed == log proves the WAL was fully truncated.
        if busy > 0 || (log >= 0 && checkpointed >= 0 && checkpointed < log) {
            return Err(format!(
                "WAL checkpoint incomplete (busy={busy}, log={log}, checkpointed={checkpointed})"
            ));
        }
    }
    Ok(())
}

/// Checkpoints WAL and copies an existing database to `<parent>/Backups/` before a schema
/// migration, retaining only the latest `MAX_PRE_MIGRATION_BACKUPS` snapshots.
fn create_pre_migration_backup(
    db: &SqliteDb,
    db_path: &str,
    from_version: i64,
    to_version: i64,
) -> Result<Option<PathBuf>, String> {
    if is_in_memory_db_path(db_path) {
        return Ok(None);
    }
    let src = Path::new(db_path);
    let Ok(meta) = fs::metadata(src) else {
        return Ok(None);
    };
    if meta.len() == 0 {
        return Ok(None);
    }

    checkpoint_wal_on_db(db)?;

    let parent = src.parent().unwrap_or_else(|| Path::new("."));
    let backup_dir = parent.join("Backups");
    fs::create_dir_all(&backup_dir)
        .map_err(|e| format!("failed to create pre-migration backup directory: {e}"))?;

    let stem = src
        .file_stem()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("notator");
    let seq = ID_SEQ.fetch_add(1, Ordering::Relaxed);
    let stamp = now_unix_ms();
    let final_name = format!("{stem}-pre-v{from_version}-to-v{to_version}-{stamp}-{seq}.sqlite");
    let tmp_path = backup_dir.join(format!(".{final_name}.tmp"));
    let final_path = backup_dir.join(&final_name);

    fs::copy(src, &tmp_path).map_err(|e| format!("failed to copy pre-migration backup: {e}"))?;
    fs::rename(&tmp_path, &final_path).map_err(|e| {
        let _ = fs::remove_file(&tmp_path);
        format!("failed to finalize pre-migration backup: {e}")
    })?;

    prune_old_backups(&backup_dir, stem);
    Ok(Some(final_path))
}

fn prune_old_backups(backup_dir: &Path, stem: &str) {
    let prefix = format!("{stem}-pre-v");
    let Ok(entries) = fs::read_dir(backup_dir) else {
        return;
    };
    let mut backups: Vec<(std::time::SystemTime, String, PathBuf)> = entries
        .filter_map(|entry| {
            let entry = entry.ok()?;
            let name = entry.file_name().to_str()?.to_string();
            if !name.starts_with(&prefix) || !name.ends_with(".sqlite") {
                return None;
            }
            let modified = entry
                .metadata()
                .ok()
                .and_then(|m| m.modified().ok())
                .unwrap_or(UNIX_EPOCH);
            Some((modified, name, entry.path()))
        })
        .collect();

    if backups.len() <= MAX_PRE_MIGRATION_BACKUPS {
        return;
    }
    backups.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| b.1.cmp(&a.1)));
    for (_, _, old_path) in backups.into_iter().skip(MAX_PRE_MIGRATION_BACKUPS) {
        let _ = fs::remove_file(old_path);
    }
}

fn migrate_v0_to_v1(db: &SqliteDb) -> Result<(), String> {
    db.exec(
        "CREATE TABLE IF NOT EXISTS folders (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS tags (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL UNIQUE
        );
        CREATE TABLE IF NOT EXISTS notebooks (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            folder_id TEXT NULL REFERENCES folders(id) ON DELETE SET NULL,
            is_pinned INTEGER NOT NULL DEFAULT 0,
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS notebook_tags (
            notebook_id TEXT NOT NULL REFERENCES notebooks(id) ON DELETE CASCADE,
            tag_id TEXT NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
            PRIMARY KEY (notebook_id, tag_id)
        );
        CREATE TABLE IF NOT EXISTS pages (
            id TEXT PRIMARY KEY,
            notebook_id TEXT NOT NULL REFERENCES notebooks(id) ON DELETE CASCADE,
            page_index INTEGER NOT NULL,
            surface INTEGER NOT NULL DEFAULT 0,
            template INTEGER NOT NULL DEFAULT 1,
            width_pt REAL NOT NULL DEFAULT 612.0,
            height_pt REAL NOT NULL DEFAULT 792.0,
            updated_at INTEGER NOT NULL,
            strokes_blob BLOB NOT NULL DEFAULT X'',
            pdf_asset_id TEXT NULL,
            pdf_page_index INTEGER NULL,
            right_margin_pt REAL NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_pages_notebook ON pages(notebook_id, page_index);
        CREATE INDEX IF NOT EXISTS idx_notebooks_folder ON notebooks(folder_id);
        CREATE INDEX IF NOT EXISTS idx_notebooks_updated ON notebooks(is_pinned DESC, updated_at DESC);
        CREATE INDEX IF NOT EXISTS idx_notebook_tags_tag_id ON notebook_tags(tag_id);",
    )?;

    // Legacy v0 databases created before PDF backgrounds or right margins keep their
    // original media sizes and start without a margin.
    let mut has_pdf_asset_id = false;
    let mut has_pdf_page_index = false;
    let mut has_right_margin = false;
    {
        let mut pragma = db.prepare("PRAGMA table_info(pages);")?;
        while pragma.step()? {
            match pragma.col_text(1).as_str() {
                "pdf_asset_id" => has_pdf_asset_id = true,
                "pdf_page_index" => has_pdf_page_index = true,
                "right_margin_pt" => has_right_margin = true,
                _ => {}
            }
        }
    }
    if !has_pdf_asset_id {
        db.exec("ALTER TABLE pages ADD COLUMN pdf_asset_id TEXT NULL;")?;
    }
    if !has_pdf_page_index {
        db.exec("ALTER TABLE pages ADD COLUMN pdf_page_index INTEGER NULL;")?;
    }
    if !has_right_margin {
        db.exec("ALTER TABLE pages ADD COLUMN right_margin_pt REAL NOT NULL DEFAULT 0;")?;
    }

    db.exec("PRAGMA user_version = 1;")
}

fn table_has_column(db: &SqliteDb, table: &str, col: &str) -> Result<bool, String> {
    let sql = format!("PRAGMA table_info({table});");
    let mut pragma = db.prepare(&sql)?;
    while pragma.step()? {
        if pragma.col_text(1) == col {
            return Ok(true);
        }
    }
    Ok(false)
}

fn add_column_if_missing(db: &SqliteDb, table: &str, col: &str, def: &str) -> Result<(), String> {
    if !table_has_column(db, table, col)? {
        db.exec(&format!("ALTER TABLE {table} ADD COLUMN {col} {def};"))?;
    }
    Ok(())
}

fn migrate_v1_to_v2(db: &SqliteDb) -> Result<(), String> {
    // 1. Add sync metadata columns to folders, notebooks, notebook_tags, and pages.
    for table in ["folders", "notebooks", "notebook_tags", "pages"] {
        add_column_if_missing(db, table, "is_deleted", "INTEGER NOT NULL DEFAULT 0")?;
        add_column_if_missing(db, table, "deleted_at", "INTEGER NULL")?;
        add_column_if_missing(db, table, "sync_dirty", "INTEGER NOT NULL DEFAULT 1")?;
        add_column_if_missing(db, table, "local_revision", "INTEGER NOT NULL DEFAULT 1")?;
        add_column_if_missing(db, table, "ck_system_fields", "BLOB NULL")?;
        add_column_if_missing(db, table, "updated_at_ms", "INTEGER NOT NULL DEFAULT 0")?;
    }
    add_column_if_missing(db, "notebooks", "is_auto_blank", "INTEGER NOT NULL DEFAULT 0")?;
    add_column_if_missing(db, "pages", "order_rank", "TEXT NOT NULL DEFAULT ''")?;
    add_column_if_missing(db, "pages", "sync_base_hash", "TEXT NULL")?;

    // 2. Rebuild `tags` without the table-level UNIQUE constraint on `name` so soft-deleted
    // tombstones never block re-creating or canonicalizing a tag with the same name.
    // Canonicalize any legacy case-variant duplicates (e.g. "Math" and "math") before building
    // the case-insensitive partial unique index so migration never fails on existing user DBs.
    db.exec(
        "CREATE TABLE IF NOT EXISTS tags_v2 (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            updated_at_ms INTEGER NOT NULL DEFAULT 0,
            is_deleted INTEGER NOT NULL DEFAULT 0,
            deleted_at INTEGER NULL,
            sync_dirty INTEGER NOT NULL DEFAULT 1,
            local_revision INTEGER NOT NULL DEFAULT 1,
            ck_system_fields BLOB NULL
        );
        INSERT INTO tags_v2 (id, name, updated_at_ms, is_deleted, deleted_at, sync_dirty, local_revision, ck_system_fields)
            SELECT id, TRIM(name), 0, 0, NULL, 1, 1, NULL FROM tags;
        DROP TABLE tags;
        ALTER TABLE tags_v2 RENAME TO tags;",
    )?;

    // Merge case-variant duplicate tags (keep MIN(id) per LOWER(name) and redirect notebook_tags).
    let mut dup_redirects: Vec<(String, String)> = Vec::new();
    {
        let mut q = db.prepare(
            "SELECT t.id, keep.keep_id
             FROM tags t
             INNER JOIN (
                 SELECT LOWER(name) AS lname, MIN(id) AS keep_id
                 FROM tags
                 GROUP BY LOWER(name)
                 HAVING COUNT(*) > 1
             ) keep ON LOWER(t.name) = keep.lname
             WHERE t.id != keep.keep_id",
        )?;
        while q.step()? {
            dup_redirects.push((q.col_text(0), q.col_text(1)));
        }
    }
    for (loser_id, winner_id) in dup_redirects {
        let mut copy = db.prepare(
            "INSERT OR IGNORE INTO notebook_tags (notebook_id, tag_id, updated_at_ms, is_deleted, deleted_at, sync_dirty, local_revision, ck_system_fields)
             SELECT notebook_id, ?1, updated_at_ms, is_deleted, deleted_at, 1, 1, NULL
             FROM notebook_tags WHERE tag_id = ?2",
        )?;
        copy.bind_text(1, &winner_id)?;
        copy.bind_text(2, &loser_id)?;
        copy.execute()?;

        let mut del_nt = db.prepare("DELETE FROM notebook_tags WHERE tag_id = ?1")?;
        del_nt.bind_text(1, &loser_id)?;
        del_nt.execute()?;

        let mut del_t = db.prepare("DELETE FROM tags WHERE id = ?1")?;
        del_t.bind_text(1, &loser_id)?;
        del_t.execute()?;
    }

    db.exec("CREATE UNIQUE INDEX IF NOT EXISTS idx_tags_name_active ON tags(LOWER(name)) WHERE is_deleted = 0;")?;

    // 3. Backfill millisecond timestamps and LexoRank `order_rank` on existing rows.
    db.exec(
        "UPDATE folders SET updated_at_ms = updated_at * 1000 WHERE updated_at_ms = 0;
         UPDATE notebooks SET updated_at_ms = updated_at * 1000 WHERE updated_at_ms = 0;
         UPDATE pages SET updated_at_ms = updated_at * 1000 WHERE updated_at_ms = 0;",
    )?;

    let mut page_ranks: Vec<(String, String)> = Vec::new();
    {
        let mut stmt = db.prepare(
            "SELECT id, page_index FROM pages WHERE order_rank = '' ORDER BY notebook_id ASC, page_index ASC, id ASC",
        )?;
        while stmt.step()? {
            let pid = stmt.col_text(0);
            let idx = stmt.col_i64(1).max(0) as u32;
            page_ranks.push((pid, rank_from_index(idx)));
        }
    }
    for (pid, rank) in page_ranks {
        let mut upd = db.prepare("UPDATE pages SET order_rank = ?1 WHERE id = ?2")?;
        upd.bind_text(1, &rank)?;
        upd.bind_text(2, &pid)?;
        upd.execute()?;
    }

    // 4. Create sync state, PDF asset tracking, scratch sheet mirroring, and deferred staging tables.
    db.exec(
        "CREATE TABLE IF NOT EXISTS sync_state (
            key TEXT PRIMARY KEY,
            value BLOB NOT NULL
        );
        CREATE TABLE IF NOT EXISTS pdf_assets (
            asset_id TEXT PRIMARY KEY,
            sha256 TEXT NOT NULL,
            byte_size INTEGER NOT NULL DEFAULT 0,
            page_count INTEGER NOT NULL DEFAULT 0,
            local_state INTEGER NOT NULL DEFAULT 2,
            sync_dirty INTEGER NOT NULL DEFAULT 1,
            is_deleted INTEGER NOT NULL DEFAULT 0,
            deleted_at INTEGER NULL,
            local_revision INTEGER NOT NULL DEFAULT 1,
            ck_system_fields BLOB NULL,
            created_at INTEGER NOT NULL DEFAULT 0,
            last_accessed_at INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE IF NOT EXISTS scratch_sheets (
            notebook_id TEXT PRIMARY KEY REFERENCES notebooks(id) ON DELETE CASCADE,
            width_pt REAL NOT NULL DEFAULT 396.0,
            height_pt REAL NOT NULL DEFAULT 612.0,
            strokes_blob BLOB NOT NULL DEFAULT X'',
            strokes_hash TEXT NOT NULL DEFAULT '',
            updated_at INTEGER NOT NULL,
            updated_at_ms INTEGER NOT NULL DEFAULT 0,
            is_deleted INTEGER NOT NULL DEFAULT 0,
            deleted_at INTEGER NULL,
            sync_dirty INTEGER NOT NULL DEFAULT 1,
            local_revision INTEGER NOT NULL DEFAULT 1,
            sync_base_hash TEXT NULL,
            ck_system_fields BLOB NULL
        );
        CREATE TABLE IF NOT EXISTS sync_deferred (
            record_type TEXT NOT NULL,
            record_id TEXT NOT NULL,
            payload_json TEXT NOT NULL,
            blob_data BLOB NULL,
            ck_system_fields BLOB NOT NULL,
            received_at INTEGER NOT NULL,
            PRIMARY KEY (record_type, record_id)
        );
        CREATE INDEX IF NOT EXISTS idx_pages_notebook_rank ON pages(notebook_id, is_deleted, order_rank, id);
        CREATE INDEX IF NOT EXISTS idx_pages_dirty ON pages(sync_dirty) WHERE sync_dirty = 1;
        CREATE INDEX IF NOT EXISTS idx_notebooks_dirty ON notebooks(sync_dirty) WHERE sync_dirty = 1;",
    )?;

    // Seed `pdf_assets` for any existing PDF-backed pages so they sync cleanly on first push.
    let now = now_unix_sec();
    let mut seed_pdf = db.prepare(
        "INSERT OR IGNORE INTO pdf_assets (asset_id, sha256, byte_size, page_count, local_state, sync_dirty, is_deleted, local_revision, created_at, last_accessed_at)
         SELECT DISTINCT pdf_asset_id, '', 0, 0, 2, 1, 0, 1, ?1, ?1
         FROM pages WHERE pdf_asset_id IS NOT NULL AND pdf_asset_id != ''",
    )?;
    seed_pdf.bind_i64(1, now)?;
    seed_pdf.execute()?;

    db.exec("PRAGMA user_version = 2;")
}

pub(crate) fn is_in_memory_db_path(db_path: &str) -> bool {
    let trimmed = db_path.trim();
    trimmed.is_empty()
        || trimmed == ":memory:"
        || (trimmed.starts_with("file:") && trimmed.contains("mode=memory"))
}

#[derive(Debug, Clone)]
pub(crate) struct PageSaveOutcome {
    pub changed: bool,
    pub new_blob_hash: Option<String>,
    pub conflict_copy_page_id: Option<String>,
}

/// Atomically persists a page's stroke blob and updates both `pages.updated_at`
/// and its parent `notebooks.updated_at` within a single `BEGIN IMMEDIATE` transaction.
///
/// When `expected_base_blob_hash` is provided and another engine/window (or remote sync)
/// already committed different non-empty strokes to `page_id` since this engine loaded it,
/// this preserves the already-committed ink on `page_id` and saves `blob` to a Zero-Loss
/// Conflict Copy sibling page right after `page_id` instead of silently overwriting ink.
/// Metadata-only edits (surface, template, right margin) leave `strokes_blob` unchanged
/// and therefore never trigger false conflict copies.
pub(crate) fn save_page_blob_checked_on_db(
    db: &SqliteDb,
    page_id: &str,
    blob: &[u8],
    now: i64,
    expected_base_blob_hash: Option<&str>,
) -> Result<PageSaveOutcome, String> {
    let now_ms = now_unix_ms() as i64;
    let new_blob_hash = crate::sync::sha256_hex(blob);
    db.exec("BEGIN IMMEDIATE")?;
    let res = (|| -> Result<PageSaveOutcome, String> {
        let existing = {
            let mut q = db.prepare(
                "SELECT local_revision, strokes_blob, notebook_id, order_rank, surface, template,
                        width_pt, height_pt, pdf_asset_id, pdf_page_index, right_margin_pt
                 FROM pages WHERE id = ?1 AND is_deleted = 0",
            )?;
            q.bind_text(1, page_id)?;
            if q.step()? {
                let pdf_idx = if q.col_is_null(9) {
                    None
                } else {
                    Some(q.col_i64(9) as i32)
                };
                Some((
                    q.col_i64(0),
                    q.col_blob(1),
                    q.col_text(2),
                    q.col_text(3),
                    q.col_i64(4),
                    q.col_i64(5),
                    q.col_f64(6),
                    q.col_f64(7),
                    q.col_opt_text(8),
                    pdf_idx,
                    q.col_f64(10),
                ))
            } else {
                None
            }
        };

        let Some((
            cur_rev,
            cur_blob,
            notebook_id,
            order_rank,
            surface,
            template,
            width_pt,
            height_pt,
            pdf_asset_id,
            pdf_page_index,
            right_margin_pt,
        )) = existing
        else {
            return Ok(PageSaveOutcome {
                changed: false,
                new_blob_hash: None,
                conflict_copy_page_id: None,
            });
        };

        if let Some(expected_hash) = expected_base_blob_hash
            && !cur_blob.is_empty()
            && cur_blob != blob
            && crate::sync::sha256_hex(&cur_blob) != expected_hash
        {
            // Sibling engine/window or remote sync committed concurrent strokes: insert a
            // Zero-Loss Conflict Copy right after `page_id` so no handwriting is ever lost.
            let next_rank = {
                let mut nq = db.prepare(
                    "SELECT order_rank FROM pages
                     WHERE notebook_id = ?1 AND is_deleted = 0 AND id != ?2 AND order_rank > ?3
                     ORDER BY order_rank ASC LIMIT 1",
                )?;
                nq.bind_text(1, &notebook_id)?;
                nq.bind_text(2, page_id)?;
                nq.bind_text(3, &order_rank)?;
                if nq.step()? {
                    Some(nq.col_text(0))
                } else {
                    None
                }
            };
            let conflict_rank = crate::sync::rank_between(&order_rank, next_rank.as_deref());
            let conflict_id = generate_id("pg");
            let mut ins = db.prepare(
                "INSERT INTO pages (id, notebook_id, page_index, order_rank, surface, template, width_pt, height_pt,
                                    updated_at, updated_at_ms, strokes_blob, pdf_asset_id, pdf_page_index, right_margin_pt,
                                    is_deleted, deleted_at, sync_dirty, local_revision, sync_base_hash, ck_system_fields)
                 VALUES (?1, ?2, 0, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, 0, NULL, 1, 1, NULL, NULL)",
            )?;
            ins.bind_text(1, &conflict_id)?;
            ins.bind_text(2, &notebook_id)?;
            ins.bind_text(3, &conflict_rank)?;
            ins.bind_i64(4, surface)?;
            ins.bind_i64(5, template)?;
            ins.bind_f64(6, width_pt)?;
            ins.bind_f64(7, height_pt)?;
            ins.bind_i64(8, now)?;
            ins.bind_i64(9, now_ms)?;
            ins.bind_blob(10, blob)?;
            ins.bind_opt_text(11, pdf_asset_id.as_deref())?;
            match pdf_page_index {
                Some(pi) => ins.bind_i64(12, i64::from(pi))?,
                None => ins.bind_null(12)?,
            }
            ins.bind_f64(13, right_margin_pt)?;
            ins.execute()?;

            let mut nb_stmt = db.prepare(
                "UPDATE notebooks
                 SET updated_at = MAX(updated_at, ?1),
                     updated_at_ms = MAX(updated_at_ms, ?2),
                     is_auto_blank = 0,
                     sync_dirty = 1,
                     local_revision = local_revision + 1
                 WHERE id = ?3",
            )?;
            nb_stmt.bind_i64(1, now)?;
            nb_stmt.bind_i64(2, now_ms)?;
            nb_stmt.bind_text(3, &notebook_id)?;
            nb_stmt.execute()?;

            return Ok(PageSaveOutcome {
                changed: true,
                new_blob_hash: Some(new_blob_hash.clone()),
                conflict_copy_page_id: Some(conflict_id),
            });
        }

        let next_rev = cur_rev + 1;
        let mut stmt = db.prepare(
            "UPDATE pages
             SET strokes_blob = ?1,
                 updated_at = ?2,
                 updated_at_ms = MAX(updated_at_ms, ?3),
                 sync_dirty = 1,
                 local_revision = ?4
             WHERE id = ?5 AND is_deleted = 0",
        )?;
        stmt.bind_blob(1, blob)?;
        stmt.bind_i64(2, now)?;
        stmt.bind_i64(3, now_ms)?;
        stmt.bind_i64(4, next_rev)?;
        stmt.bind_text(5, page_id)?;
        stmt.execute()?;
        let changed = db.changes() > 0;
        if changed {
            let mut nb_stmt = db.prepare(
                "UPDATE notebooks
                 SET updated_at = MAX(updated_at, ?1),
                     updated_at_ms = MAX(updated_at_ms, ?2),
                     is_auto_blank = 0,
                     sync_dirty = 1,
                     local_revision = local_revision + 1
                 WHERE id = ?3",
            )?;
            nb_stmt.bind_i64(1, now)?;
            nb_stmt.bind_i64(2, now_ms)?;
            nb_stmt.bind_text(3, &notebook_id)?;
            nb_stmt.execute()?;
        }
        Ok(PageSaveOutcome {
            changed,
            new_blob_hash: if changed { Some(new_blob_hash.clone()) } else { None },
            conflict_copy_page_id: None,
        })
    })();

    match res {
        Ok(outcome) => {
            if let Err(e) = db.exec("COMMIT") {
                let _ = db.exec("ROLLBACK");
                return Err(e);
            }
            Ok(outcome)
        }
        Err(e) => {
            let _ = db.exec("ROLLBACK");
            Err(e)
        }
    }
}

/// Atomically persists a page's stroke blob without base-revision checking.
pub(crate) fn save_page_blob_on_db(
    db: &SqliteDb,
    page_id: &str,
    blob: &[u8],
    now: i64,
) -> Result<bool, String> {
    Ok(save_page_blob_checked_on_db(db, page_id, blob, now, None)?.changed)
}

fn fill_csprng_bytes(buf: &mut [u8; 16]) {
    #[cfg(target_vendor = "apple")]
    {
        unsafe extern "C" {
            fn arc4random_buf(buf: *mut std::ffi::c_void, nbytes: usize);
        }
        unsafe {
            arc4random_buf(buf.as_mut_ptr().cast(), buf.len());
        }
    }
    #[cfg(not(target_vendor = "apple"))]
    {
        use std::io::Read;
        if let Ok(mut f) = fs::File::open("/dev/urandom")
            && f.read_exact(buf).is_ok()
        {
            return;
        }
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0u128, |d| d.as_nanos()) as u64;
        let seq = ID_SEQ.fetch_add(1, Ordering::Relaxed);
        let mut z1 = nanos.wrapping_add(seq.wrapping_mul(0x9E37_79B9_7F4A_7C15));
        z1 = (z1 ^ (z1 >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        let mut z2 = z1.wrapping_add(0x94D0_49BB_1331_11EB);
        z2 = (z2 ^ (z2 >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        buf[..8].copy_from_slice(&z1.to_le_bytes());
        buf[8..].copy_from_slice(&z2.to_le_bytes());
    }
}

/// Generates a globally unique, OS CSPRNG-backed UUIDv4 identifier prefixed by entity kind.
pub(crate) fn generate_id(prefix: &str) -> String {
    let mut b = [0u8; 16];
    fill_csprng_bytes(&mut b);
    // RFC 4122 version 4 & variant 1 bits.
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let hi = u64::from_be_bytes([b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7]]);
    let lo = u64::from_be_bytes([b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]]);
    format!("{prefix}_{hi:016x}{lo:016x}")
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct FolderInfo {
    pub id: String,
    pub name: String,
    pub created_at: i64,
    pub updated_at: i64,
    pub notebook_count: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TagInfo {
    pub id: String,
    pub name: String,
    pub notebook_count: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TagRef {
    pub id: String,
    pub name: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PageInfo {
    pub id: String,
    pub notebook_id: String,
    pub page_index: u32,
    pub surface: u32,
    pub template: u32,
    pub width_pt: f32,
    pub height_pt: f32,
    pub updated_at: i64,
    #[serde(default)]
    pub pdf_asset_id: Option<String>,
    #[serde(default)]
    pub pdf_page_index: Option<i32>,
    #[serde(default)]
    pub right_margin_pt: f32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NotebookSummary {
    pub id: String,
    pub title: String,
    pub folder_id: Option<String>,
    pub is_pinned: bool,
    pub created_at: i64,
    pub updated_at: i64,
    pub page_count: u32,
    pub first_page_id: String,
    pub first_page_surface: u32,
    pub first_page_template: u32,
    pub first_page_width_pt: f32,
    pub first_page_height_pt: f32,
    pub tags: Vec<TagRef>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NotebookDetail {
    pub id: String,
    pub title: String,
    pub folder_id: Option<String>,
    pub is_pinned: bool,
    pub created_at: i64,
    pub updated_at: i64,
    pub page_count: u32,
    pub first_page_id: String,
    pub first_page_surface: u32,
    pub first_page_template: u32,
    pub first_page_width_pt: f32,
    pub first_page_height_pt: f32,
    pub tags: Vec<TagRef>,
    pub pages: Vec<PageInfo>,
}

pub struct Storage {
    pub(crate) db: SqliteDb,
}

impl Storage {
    pub fn open(db_path: &str) -> Result<Self, String> {
        let db = SqliteDb::open(db_path)?;
        // Enable WAL mode (gracefully no-ops to 'memory' for :memory: DBs) & foreign keys.
        db.exec(
            "PRAGMA journal_mode = WAL;
             PRAGMA synchronous = NORMAL;
             PRAGMA foreign_keys = ON;",
        )?;

        let current_version = read_user_version(&db)?;
        if current_version > CURRENT_SCHEMA_VERSION {
            return Err(format!(
                "database schema version {current_version} is newer than supported version {CURRENT_SCHEMA_VERSION}"
            ));
        }

        if current_version < CURRENT_SCHEMA_VERSION {
            let existing = has_existing_schema(&db)?;
            if existing {
                let _ = create_pre_migration_backup(
                    &db,
                    db_path,
                    current_version,
                    CURRENT_SCHEMA_VERSION,
                )?;
            }

            // Disable foreign_keys around the v1->v2 `tags` table rebuild per SQLite's ALTER TABLE guide.
            if current_version < 2 {
                db.exec("PRAGMA foreign_keys = OFF;")?;
            }
            db.exec("BEGIN IMMEDIATE")?;
            let migrate_res = (|| -> Result<(), String> {
                let mut v = current_version;
                if v < 1 {
                    migrate_v0_to_v1(&db)?;
                    v = 1;
                }
                if v < 2 {
                    migrate_v1_to_v2(&db)?;
                    v = 2;
                }
                debug_assert_eq!(v, CURRENT_SCHEMA_VERSION);
                Ok(())
            })();

            match migrate_res {
                Ok(()) => {
                    db.exec("COMMIT")?;
                    db.exec("PRAGMA foreign_keys = ON;")?;
                }
                Err(e) => {
                    let _ = db.exec("ROLLBACK");
                    let _ = db.exec("PRAGMA foreign_keys = ON;");
                    return Err(e);
                }
            }
        }

        Ok(Self { db })
    }

    pub fn journal_mode(&self) -> Result<String, String> {
        let mut stmt = self.db.prepare("PRAGMA journal_mode;")?;
        if stmt.step()? {
            Ok(stmt.col_text(0))
        } else {
            Ok(String::new())
        }
    }

    pub fn schema_version(&self) -> Result<i64, String> {
        read_user_version(&self.db)
    }

    pub fn checkpoint_wal(&self) -> Result<(), String> {
        checkpoint_wal_on_db(&self.db)
    }

    pub fn referenced_pdf_asset_ids(&self) -> Result<Vec<String>, String> {
        let mut stmt = self.db.prepare(
            "SELECT DISTINCT pdf_asset_id
             FROM pages
             WHERE is_deleted = 0 AND pdf_asset_id IS NOT NULL AND pdf_asset_id != ''
             ORDER BY pdf_asset_id ASC",
        )?;
        let mut out = Vec::new();
        while stmt.step()? {
            out.push(stmt.col_text(0));
        }
        Ok(out)
    }

    // ---- Folders ----

    pub fn create_folder(&self, name: &str) -> Result<FolderInfo, String> {
        let id = generate_id("fld");
        let now = now_unix_sec();
        let now_ms = now_unix_ms() as i64;
        let trimmed = name.trim();
        let final_name = if trimmed.is_empty() {
            "Untitled Folder"
        } else {
            trimmed
        };
        let mut stmt = self.db.prepare(
            "INSERT INTO folders (id, name, created_at, updated_at, updated_at_ms, is_deleted, sync_dirty, local_revision)
             VALUES (?1, ?2, ?3, ?4, ?5, 0, 1, 1)",
        )?;
        stmt.bind_text(1, &id)?;
        stmt.bind_text(2, final_name)?;
        stmt.bind_i64(3, now)?;
        stmt.bind_i64(4, now)?;
        stmt.bind_i64(5, now_ms)?;
        stmt.execute()?;
        Ok(FolderInfo {
            id,
            name: final_name.to_string(),
            created_at: now,
            updated_at: now,
            notebook_count: 0,
        })
    }

    pub fn rename_folder(&self, folder_id: &str, new_name: &str) -> Result<bool, String> {
        let now = now_unix_sec();
        let now_ms = now_unix_ms() as i64;
        let mut stmt = self.db.prepare(
            "UPDATE folders
             SET name = ?1, updated_at = ?2, updated_at_ms = ?3, sync_dirty = 1, local_revision = local_revision + 1
             WHERE id = ?4 AND is_deleted = 0",
        )?;
        stmt.bind_text(1, new_name.trim())?;
        stmt.bind_i64(2, now)?;
        stmt.bind_i64(3, now_ms)?;
        stmt.bind_text(4, folder_id)?;
        stmt.execute()?;
        Ok(self.db.changes() > 0)
    }

    pub fn delete_folder(&self, folder_id: &str) -> Result<bool, String> {
        let now = now_unix_sec();
        let now_ms = now_unix_ms() as i64;
        self.db.exec("BEGIN IMMEDIATE")?;
        let res = (|| -> Result<bool, String> {
            let mut stmt = self.db.prepare(
                "UPDATE folders
                 SET is_deleted = 1, deleted_at = ?1, updated_at = ?2, updated_at_ms = ?1,
                     sync_dirty = 1, local_revision = local_revision + 1
                 WHERE id = ?3 AND is_deleted = 0",
            )?;
            stmt.bind_i64(1, now_ms)?;
            stmt.bind_i64(2, now)?;
            stmt.bind_text(3, folder_id)?;
            stmt.execute()?;
            let changed = self.db.changes() > 0;
            if changed {
                let mut nb = self.db.prepare(
                    "UPDATE notebooks
                     SET folder_id = NULL, updated_at = ?1, updated_at_ms = ?2,
                         sync_dirty = 1, local_revision = local_revision + 1
                     WHERE folder_id = ?3 AND is_deleted = 0",
                )?;
                nb.bind_i64(1, now)?;
                nb.bind_i64(2, now_ms)?;
                nb.bind_text(3, folder_id)?;
                nb.execute()?;
            }
            Ok(changed)
        })();
        match res {
            Ok(changed) => {
                self.db.exec("COMMIT")?;
                Ok(changed)
            }
            Err(e) => {
                let _ = self.db.exec("ROLLBACK");
                Err(e)
            }
        }
    }

    pub fn list_folders(&self) -> Result<Vec<FolderInfo>, String> {
        let mut stmt = self.db.prepare(
            "SELECT f.id, f.name, f.created_at, f.updated_at, COUNT(n.id)
             FROM folders f
             LEFT JOIN notebooks n ON n.folder_id = f.id AND n.is_deleted = 0
             WHERE f.is_deleted = 0
             GROUP BY f.id
             ORDER BY f.name COLLATE NOCASE ASC",
        )?;
        let mut out = Vec::new();
        while stmt.step()? {
            out.push(FolderInfo {
                id: stmt.col_text(0),
                name: stmt.col_text(1),
                created_at: stmt.col_i64(2),
                updated_at: stmt.col_i64(3),
                notebook_count: stmt.col_i64(4).max(0) as u32,
            });
        }
        Ok(out)
    }

    // ---- Tags ----

    pub fn create_tag(&self, name: &str) -> Result<TagInfo, String> {
        let clean = name.trim().trim_start_matches('#');
        if clean.is_empty() {
            return Err("tag name cannot be empty".into());
        }
        let now_ms = now_unix_ms() as i64;
        // Return existing active tag if name already exists (idempotent), or resurrect a tombstone.
        {
            let mut check = self.db.prepare(
                "SELECT id, name, is_deleted FROM tags WHERE LOWER(name) = LOWER(?1) ORDER BY is_deleted ASC LIMIT 1",
            )?;
            check.bind_text(1, clean)?;
            if check.step()? {
                let id = check.col_text(0);
                let existing_name = check.col_text(1);
                let is_deleted = check.col_i64(2) != 0;
                drop(check);
                if is_deleted {
                    let mut res = self.db.prepare(
                        "UPDATE tags
                         SET name = ?1, is_deleted = 0, deleted_at = NULL, updated_at_ms = ?2,
                             sync_dirty = 1, local_revision = local_revision + 1
                         WHERE id = ?3",
                    )?;
                    res.bind_text(1, clean)?;
                    res.bind_i64(2, now_ms)?;
                    res.bind_text(3, &id)?;
                    res.execute()?;
                    return Ok(TagInfo {
                        id,
                        name: clean.to_string(),
                        notebook_count: 0,
                    });
                }
                let count = self.tag_notebook_count(&id)?;
                return Ok(TagInfo {
                    id,
                    name: existing_name,
                    notebook_count: count,
                });
            }
        }
        let id = generate_id("tag");
        let mut stmt = self.db.prepare(
            "INSERT INTO tags (id, name, updated_at_ms, is_deleted, sync_dirty, local_revision)
             VALUES (?1, ?2, ?3, 0, 1, 1)",
        )?;
        stmt.bind_text(1, &id)?;
        stmt.bind_text(2, clean)?;
        stmt.bind_i64(3, now_ms)?;
        stmt.execute()?;
        Ok(TagInfo {
            id,
            name: clean.to_string(),
            notebook_count: 0,
        })
    }

    fn tag_notebook_count(&self, tag_id: &str) -> Result<u32, String> {
        let mut stmt = self.db.prepare(
            "SELECT COUNT(*) FROM notebook_tags nt
             INNER JOIN notebooks n ON n.id = nt.notebook_id AND n.is_deleted = 0
             WHERE nt.tag_id = ?1 AND nt.is_deleted = 0",
        )?;
        stmt.bind_text(1, tag_id)?;
        if stmt.step()? {
            Ok(stmt.col_i64(0).max(0) as u32)
        } else {
            Ok(0)
        }
    }

    pub fn delete_tag(&self, tag_id: &str) -> Result<bool, String> {
        let now_ms = now_unix_ms() as i64;
        self.db.exec("BEGIN IMMEDIATE")?;
        let res = (|| -> Result<bool, String> {
            let mut stmt = self.db.prepare(
                "UPDATE tags
                 SET is_deleted = 1, deleted_at = ?1, updated_at_ms = ?1,
                     sync_dirty = 1, local_revision = local_revision + 1
                 WHERE id = ?2 AND is_deleted = 0",
            )?;
            stmt.bind_i64(1, now_ms)?;
            stmt.bind_text(2, tag_id)?;
            stmt.execute()?;
            let changed = self.db.changes() > 0;
            if changed {
                let mut nt = self.db.prepare(
                    "UPDATE notebook_tags
                     SET is_deleted = 1, deleted_at = ?1, updated_at_ms = ?1,
                         sync_dirty = 1, local_revision = local_revision + 1
                     WHERE tag_id = ?2 AND is_deleted = 0",
                )?;
                nt.bind_i64(1, now_ms)?;
                nt.bind_text(2, tag_id)?;
                nt.execute()?;
            }
            Ok(changed)
        })();
        match res {
            Ok(changed) => {
                self.db.exec("COMMIT")?;
                Ok(changed)
            }
            Err(e) => {
                let _ = self.db.exec("ROLLBACK");
                Err(e)
            }
        }
    }

    pub fn list_tags(&self) -> Result<Vec<TagInfo>, String> {
        let mut stmt = self.db.prepare(
            "SELECT t.id, t.name, COUNT(n.id)
             FROM tags t
             LEFT JOIN notebook_tags nt ON nt.tag_id = t.id AND nt.is_deleted = 0
             LEFT JOIN notebooks n ON n.id = nt.notebook_id AND n.is_deleted = 0
             WHERE t.is_deleted = 0
             GROUP BY t.id
             ORDER BY t.name COLLATE NOCASE ASC",
        )?;
        let mut out = Vec::new();
        while stmt.step()? {
            out.push(TagInfo {
                id: stmt.col_text(0),
                name: stmt.col_text(1),
                notebook_count: stmt.col_i64(2).max(0) as u32,
            });
        }
        Ok(out)
    }

    pub fn add_notebook_tag(&self, notebook_id: &str, tag_id: &str) -> Result<bool, String> {
        let now_ms = now_unix_ms() as i64;
        let mut stmt = self.db.prepare(
            "INSERT INTO notebook_tags (notebook_id, tag_id, updated_at_ms, is_deleted, deleted_at, sync_dirty, local_revision)
             VALUES (?1, ?2, ?3, 0, NULL, 1, 1)
             ON CONFLICT(notebook_id, tag_id) DO UPDATE SET
                is_deleted = 0, deleted_at = NULL, updated_at_ms = excluded.updated_at_ms,
                sync_dirty = 1, local_revision = notebook_tags.local_revision + 1",
        )?;
        stmt.bind_text(1, notebook_id)?;
        stmt.bind_text(2, tag_id)?;
        stmt.bind_i64(3, now_ms)?;
        stmt.execute()?;
        let _ = self.clear_auto_blank(notebook_id);
        Ok(true)
    }

    pub fn remove_notebook_tag(&self, notebook_id: &str, tag_id: &str) -> Result<bool, String> {
        let now_ms = now_unix_ms() as i64;
        let mut stmt = self.db.prepare(
            "UPDATE notebook_tags
             SET is_deleted = 1, deleted_at = ?1, updated_at_ms = ?1,
                 sync_dirty = 1, local_revision = local_revision + 1
             WHERE notebook_id = ?2 AND tag_id = ?3 AND is_deleted = 0",
        )?;
        stmt.bind_i64(1, now_ms)?;
        stmt.bind_text(2, notebook_id)?;
        stmt.bind_text(3, tag_id)?;
        stmt.execute()?;
        Ok(self.db.changes() > 0)
    }

    fn tags_for_notebook(&self, notebook_id: &str) -> Result<Vec<TagRef>, String> {
        let mut stmt = self.db.prepare(
            "SELECT t.id, t.name
             FROM tags t
             INNER JOIN notebook_tags nt ON nt.tag_id = t.id AND nt.is_deleted = 0
             WHERE nt.notebook_id = ?1 AND t.is_deleted = 0
             ORDER BY t.name COLLATE NOCASE ASC",
        )?;
        stmt.bind_text(1, notebook_id)?;
        let mut tags = Vec::new();
        while stmt.step()? {
            tags.push(TagRef {
                id: stmt.col_text(0),
                name: stmt.col_text(1),
            });
        }
        Ok(tags)
    }

    // ---- Notebooks ----

    pub fn create_notebook(
        &self,
        title: &str,
        folder_id: Option<&str>,
        surface: NotatorPaperSurface,
        template: NotatorPaperTemplate,
    ) -> Result<NotebookSummary, String> {
        self.create_notebook_with_size(
            title,
            folder_id,
            surface,
            template,
            DEFAULT_PAGE_WIDTH_PT,
            DEFAULT_PAGE_HEIGHT_PT,
        )
    }

    pub fn create_notebook_with_size(
        &self,
        title: &str,
        folder_id: Option<&str>,
        surface: NotatorPaperSurface,
        template: NotatorPaperTemplate,
        width_pt: f32,
        height_pt: f32,
    ) -> Result<NotebookSummary, String> {
        let nb_id = generate_id("nb");
        let page_id = generate_id("pg");
        let now = now_unix_sec();
        let now_ms = now_unix_ms() as i64;
        let first_rank = rank_from_index(0);
        let w = if width_pt > 32.0 {
            width_pt
        } else {
            DEFAULT_PAGE_WIDTH_PT
        };
        let h = if height_pt > 32.0 {
            height_pt
        } else {
            DEFAULT_PAGE_HEIGHT_PT
        };
        let clean_title = title.trim();
        let final_title = if clean_title.is_empty() {
            "Untitled Note"
        } else {
            clean_title
        };

        self.db.exec("BEGIN IMMEDIATE")?;
        let res = (|| -> Result<(), String> {
            let mut nb_stmt = self.db.prepare(
                "INSERT INTO notebooks (id, title, folder_id, is_pinned, created_at, updated_at, updated_at_ms, is_deleted, is_auto_blank, sync_dirty, local_revision)
                 VALUES (?1, ?2, ?3, 0, ?4, ?5, ?6, 0, 0, 1, 1)",
            )?;
            nb_stmt.bind_text(1, &nb_id)?;
            nb_stmt.bind_text(2, final_title)?;
            nb_stmt.bind_opt_text(3, folder_id)?;
            nb_stmt.bind_i64(4, now)?;
            nb_stmt.bind_i64(5, now)?;
            nb_stmt.bind_i64(6, now_ms)?;
            nb_stmt.execute()?;

            let mut pg_stmt = self.db.prepare(
                "INSERT INTO pages (id, notebook_id, page_index, order_rank, surface, template, width_pt, height_pt, updated_at, updated_at_ms, strokes_blob, is_deleted, sync_dirty, local_revision)
                 VALUES (?1, ?2, 0, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, 0, 1, 1)",
            )?;
            pg_stmt.bind_text(1, &page_id)?;
            pg_stmt.bind_text(2, &nb_id)?;
            pg_stmt.bind_text(3, &first_rank)?;
            pg_stmt.bind_i64(4, surface as i64)?;
            pg_stmt.bind_i64(5, template as i64)?;
            pg_stmt.bind_f64(6, w as f64)?;
            pg_stmt.bind_f64(7, h as f64)?;
            pg_stmt.bind_i64(8, now)?;
            pg_stmt.bind_i64(9, now_ms)?;
            pg_stmt.bind_blob(10, &[])?;
            pg_stmt.execute()?;
            Ok(())
        })();

        match res {
            Ok(()) => self.db.exec("COMMIT")?,
            Err(e) => {
                let _ = self.db.exec("ROLLBACK");
                return Err(e);
            }
        }

        Ok(NotebookSummary {
            id: nb_id,
            title: final_title.to_string(),
            folder_id: folder_id.map(str::to_string),
            is_pinned: false,
            created_at: now,
            updated_at: now,
            page_count: 1,
            first_page_id: page_id,
            first_page_surface: surface as u32,
            first_page_template: template as u32,
            first_page_width_pt: w,
            first_page_height_pt: h,
            tags: Vec::new(),
        })
    }

    pub fn list_notebooks(
        &self,
        folder_id: Option<&str>,
        tag_id: Option<&str>,
        pinned_only: bool,
        search_query: Option<&str>,
    ) -> Result<Vec<NotebookSummary>, String> {
        // Compute the indexed page count once per matching notebook, before joining
        // its tags. Filtering by one tag must still return all the notebook's tags.
        let mut sql = String::from(
            "WITH summaries AS MATERIALIZED (
                SELECT n.rowid AS notebook_rowid, n.id, n.title, n.folder_id, n.is_pinned,
                       n.created_at, n.updated_at, n.updated_at_ms,
                       (SELECT COUNT(*) FROM pages WHERE notebook_id = n.id AND is_deleted = 0) AS page_count,
                       (SELECT rowid FROM pages WHERE notebook_id = n.id AND is_deleted = 0
                        ORDER BY order_rank, id LIMIT 1) AS first_page
                FROM notebooks n",
        );
        if tag_id.is_some() {
            sql.push_str(
                " INNER JOIN notebook_tags nt ON nt.notebook_id = n.id AND nt.is_deleted = 0",
            );
        }
        let mut conditions: Vec<&str> = vec!["n.is_deleted = 0"];
        if folder_id.is_some() {
            conditions.push("n.folder_id = ?1");
        }
        if tag_id.is_some() {
            conditions.push("nt.tag_id = ?2");
        }
        if pinned_only {
            conditions.push("n.is_pinned = 1");
        }
        if search_query.is_some_and(|q| !q.trim().is_empty()) {
            conditions.push("LOWER(n.title) LIKE LOWER(?3)");
        }
        sql.push_str(" WHERE ");
        sql.push_str(&conditions.join(" AND "));
        // Keep rows for each notebook together even when timestamps tie.
        sql.push_str(
            ")
             SELECT n.id, n.title, n.folder_id, n.is_pinned, n.created_at, n.updated_at,
                    n.page_count, p.id, p.surface, p.template, p.width_pt, p.height_pt, t.id, t.name
             FROM summaries n
             LEFT JOIN pages p ON p.rowid = n.first_page
             LEFT JOIN notebook_tags links ON links.notebook_id = n.id AND links.is_deleted = 0
             LEFT JOIN tags t ON t.id = links.tag_id AND t.is_deleted = 0
             ORDER BY n.is_pinned DESC, n.updated_at DESC, n.updated_at_ms DESC,
                      n.notebook_rowid, t.name COLLATE NOCASE",
        );

        let mut stmt = self.db.prepare(&sql)?;
        if let Some(fid) = folder_id {
            stmt.bind_text(1, fid)?;
        }
        if let Some(tid) = tag_id {
            stmt.bind_text(2, tid)?;
        }
        if let Some(q) = search_query.map(str::trim).filter(|q| !q.is_empty()) {
            let pattern = format!("%{q}%");
            stmt.bind_text(3, &pattern)?;
        }

        let mut out: Vec<NotebookSummary> = Vec::new();
        while stmt.step()? {
            let id = stmt.col_text(0);
            let tag = stmt.col_opt_text(12).map(|id| TagRef {
                id,
                name: stmt.col_text(13),
            });
            if let Some(last) = out.last_mut()
                && last.id == id
            {
                last.tags.extend(tag);
                continue;
            }
            let page_count = stmt.col_i64(6) as u32;
            out.push(NotebookSummary {
                id,
                title: stmt.col_text(1),
                folder_id: stmt.col_opt_text(2),
                is_pinned: stmt.col_i64(3) != 0,
                created_at: stmt.col_i64(4),
                updated_at: stmt.col_i64(5),
                page_count,
                first_page_id: stmt.col_text(7),
                first_page_surface: stmt.col_i64(8).max(0) as u32,
                first_page_template: stmt.col_i64(9).max(0) as u32,
                first_page_width_pt: if page_count == 0 {
                    DEFAULT_PAGE_WIDTH_PT
                } else {
                    stmt.col_f64(10) as f32
                },
                first_page_height_pt: if page_count == 0 {
                    DEFAULT_PAGE_HEIGHT_PT
                } else {
                    stmt.col_f64(11) as f32
                },
                tags: tag.into_iter().collect(),
            });
        }
        Ok(out)
    }

    pub fn get_notebook(&self, notebook_id: &str) -> Result<Option<NotebookDetail>, String> {
        let mut stmt = self.db.prepare(
            "SELECT id, title, folder_id, is_pinned, created_at, updated_at
             FROM notebooks WHERE id = ?1 AND is_deleted = 0",
        )?;
        stmt.bind_text(1, notebook_id)?;
        if !stmt.step()? {
            return Ok(None);
        }
        let id = stmt.col_text(0);
        let title = stmt.col_text(1);
        let folder_id = stmt.col_opt_text(2);
        let is_pinned = stmt.col_i64(3) != 0;
        let created_at = stmt.col_i64(4);
        let updated_at = stmt.col_i64(5);
        drop(stmt);

        let pages = self.list_pages(&id)?;
        let first = pages.first();
        let tags = self.tags_for_notebook(&id)?;
        Ok(Some(NotebookDetail {
            id,
            title,
            folder_id,
            is_pinned,
            created_at,
            updated_at,
            page_count: pages.len() as u32,
            first_page_id: first.map_or_else(String::new, |p| p.id.clone()),
            first_page_surface: first.map_or(0, |p| p.surface),
            first_page_template: first.map_or(0, |p| p.template),
            first_page_width_pt: first.map_or(DEFAULT_PAGE_WIDTH_PT, |p| p.width_pt),
            first_page_height_pt: first.map_or(DEFAULT_PAGE_HEIGHT_PT, |p| p.height_pt),
            tags,
            pages,
        }))
    }

    pub fn rename_notebook(&self, notebook_id: &str, new_title: &str) -> Result<bool, String> {
        let now = now_unix_sec();
        let now_ms = now_unix_ms() as i64;
        let mut stmt = self.db.prepare(
            "UPDATE notebooks
             SET title = ?1, updated_at = ?2, updated_at_ms = ?3, is_auto_blank = 0,
                 sync_dirty = 1, local_revision = local_revision + 1
             WHERE id = ?4 AND is_deleted = 0",
        )?;
        stmt.bind_text(1, new_title.trim())?;
        stmt.bind_i64(2, now)?;
        stmt.bind_i64(3, now_ms)?;
        stmt.bind_text(4, notebook_id)?;
        stmt.execute()?;
        Ok(self.db.changes() > 0)
    }

    pub fn set_notebook_pinned(&self, notebook_id: &str, pinned: bool) -> Result<bool, String> {
        let now = now_unix_sec();
        let now_ms = now_unix_ms() as i64;
        let mut stmt = self.db.prepare(
            "UPDATE notebooks
             SET is_pinned = ?1, updated_at = ?2, updated_at_ms = ?3, is_auto_blank = 0,
                 sync_dirty = 1, local_revision = local_revision + 1
             WHERE id = ?4 AND is_deleted = 0",
        )?;
        stmt.bind_i64(1, i64::from(pinned))?;
        stmt.bind_i64(2, now)?;
        stmt.bind_i64(3, now_ms)?;
        stmt.bind_text(4, notebook_id)?;
        stmt.execute()?;
        Ok(self.db.changes() > 0)
    }

    pub fn move_notebook_folder(
        &self,
        notebook_id: &str,
        folder_id: Option<&str>,
    ) -> Result<bool, String> {
        let now = now_unix_sec();
        let now_ms = now_unix_ms() as i64;
        let mut stmt = self.db.prepare(
            "UPDATE notebooks
             SET folder_id = ?1, updated_at = ?2, updated_at_ms = ?3, is_auto_blank = 0,
                 sync_dirty = 1, local_revision = local_revision + 1
             WHERE id = ?4 AND is_deleted = 0",
        )?;
        stmt.bind_opt_text(1, folder_id)?;
        stmt.bind_i64(2, now)?;
        stmt.bind_i64(3, now_ms)?;
        stmt.bind_text(4, notebook_id)?;
        stmt.execute()?;
        Ok(self.db.changes() > 0)
    }

    pub fn duplicate_notebook(&self, notebook_id: &str) -> Result<NotebookSummary, String> {
        let orig = self
            .get_notebook(notebook_id)?
            .ok_or_else(|| "notebook not found".to_string())?;
        let new_nb_id = generate_id("nb");
        let now = now_unix_sec();
        let now_ms = now_unix_ms() as i64;
        let new_title = format!("{} Copy", orig.title);

        let mut page_blobs = Vec::with_capacity(orig.pages.len());
        for p in &orig.pages {
            let blob = self.load_page_blob(&p.id)?;
            page_blobs.push((p, blob));
        }

        self.db.exec("BEGIN IMMEDIATE")?;
        let mut first_page_id = String::new();
        let res = (|| -> Result<(), String> {
            let mut nb_stmt = self.db.prepare(
                "INSERT INTO notebooks (id, title, folder_id, is_pinned, created_at, updated_at, updated_at_ms, is_deleted, is_auto_blank, sync_dirty, local_revision)
                 VALUES (?1, ?2, ?3, 0, ?4, ?5, ?6, 0, 0, 1, 1)",
            )?;
            nb_stmt.bind_text(1, &new_nb_id)?;
            nb_stmt.bind_text(2, &new_title)?;
            nb_stmt.bind_opt_text(3, orig.folder_id.as_deref())?;
            nb_stmt.bind_i64(4, now)?;
            nb_stmt.bind_i64(5, now)?;
            nb_stmt.bind_i64(6, now_ms)?;
            nb_stmt.execute()?;

            for tag in &orig.tags {
                let mut t_stmt = self.db.prepare(
                    "INSERT OR IGNORE INTO notebook_tags (notebook_id, tag_id, updated_at_ms, is_deleted, sync_dirty, local_revision)
                     VALUES (?1, ?2, ?3, 0, 1, 1)",
                )?;
                t_stmt.bind_text(1, &new_nb_id)?;
                t_stmt.bind_text(2, &tag.id)?;
                t_stmt.bind_i64(3, now_ms)?;
                t_stmt.execute()?;
            }

            for (idx, (p, blob)) in page_blobs.iter().enumerate() {
                let new_pg_id = generate_id("pg");
                let rank = rank_from_index(idx as u32);
                if idx == 0 {
                    first_page_id = new_pg_id.clone();
                }
                let mut p_stmt = self.db.prepare(
                    "INSERT INTO pages (id, notebook_id, page_index, order_rank, surface, template, width_pt, height_pt, updated_at, updated_at_ms, strokes_blob, pdf_asset_id, pdf_page_index, right_margin_pt, is_deleted, sync_dirty, local_revision)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, 0, 1, 1)",
                )?;
                p_stmt.bind_text(1, &new_pg_id)?;
                p_stmt.bind_text(2, &new_nb_id)?;
                p_stmt.bind_i64(3, idx as i64)?;
                p_stmt.bind_text(4, &rank)?;
                p_stmt.bind_i64(5, p.surface as i64)?;
                p_stmt.bind_i64(6, p.template as i64)?;
                p_stmt.bind_f64(7, p.width_pt as f64)?;
                p_stmt.bind_f64(8, p.height_pt as f64)?;
                p_stmt.bind_i64(9, now)?;
                p_stmt.bind_i64(10, now_ms)?;
                p_stmt.bind_blob(11, blob)?;
                p_stmt.bind_opt_text(12, p.pdf_asset_id.as_deref())?;
                match p.pdf_page_index {
                    Some(pi) => p_stmt.bind_i64(13, i64::from(pi))?,
                    None => p_stmt.bind_null(13)?,
                }
                p_stmt.bind_f64(14, p.right_margin_pt as f64)?;
                p_stmt.execute()?;
            }
            Ok(())
        })();

        match res {
            Ok(()) => self.db.exec("COMMIT")?,
            Err(e) => {
                let _ = self.db.exec("ROLLBACK");
                return Err(e);
            }
        }

        Ok(NotebookSummary {
            id: new_nb_id,
            title: new_title,
            folder_id: orig.folder_id,
            is_pinned: false,
            created_at: now,
            updated_at: now,
            page_count: orig.pages.len() as u32,
            first_page_id,
            first_page_surface: orig.first_page_surface,
            first_page_template: orig.first_page_template,
            first_page_width_pt: orig.first_page_width_pt,
            first_page_height_pt: orig.first_page_height_pt,
            tags: orig.tags,
        })
    }

    pub fn delete_notebook(&self, notebook_id: &str) -> Result<bool, String> {
        let now = now_unix_sec();
        let now_ms = now_unix_ms() as i64;
        self.db.exec("BEGIN IMMEDIATE")?;
        let res = (|| -> Result<bool, String> {
            let mut stmt = self.db.prepare(
                "UPDATE notebooks
                 SET is_deleted = 1, deleted_at = ?1, updated_at = ?2, updated_at_ms = ?1,
                     sync_dirty = 1, local_revision = local_revision + 1
                 WHERE id = ?3 AND is_deleted = 0",
            )?;
            stmt.bind_i64(1, now_ms)?;
            stmt.bind_i64(2, now)?;
            stmt.bind_text(3, notebook_id)?;
            stmt.execute()?;
            let changed = self.db.changes() > 0;
            if changed {
                let mut pg = self.db.prepare(
                    "UPDATE pages
                     SET is_deleted = 1, deleted_at = ?1, updated_at = ?2, updated_at_ms = ?1,
                         sync_dirty = 1, local_revision = local_revision + 1
                     WHERE notebook_id = ?3 AND is_deleted = 0",
                )?;
                pg.bind_i64(1, now_ms)?;
                pg.bind_i64(2, now)?;
                pg.bind_text(3, notebook_id)?;
                pg.execute()?;

                let mut nt = self.db.prepare(
                    "UPDATE notebook_tags
                     SET is_deleted = 1, deleted_at = ?1, updated_at_ms = ?1,
                         sync_dirty = 1, local_revision = local_revision + 1
                     WHERE notebook_id = ?2 AND is_deleted = 0",
                )?;
                nt.bind_i64(1, now_ms)?;
                nt.bind_text(2, notebook_id)?;
                nt.execute()?;

                let mut scr = self.db.prepare(
                    "UPDATE scratch_sheets
                     SET is_deleted = 1, deleted_at = ?1, updated_at = ?2, updated_at_ms = ?1,
                         sync_dirty = 1, local_revision = local_revision + 1
                     WHERE notebook_id = ?3 AND is_deleted = 0",
                )?;
                scr.bind_i64(1, now_ms)?;
                scr.bind_i64(2, now)?;
                scr.bind_text(3, notebook_id)?;
                scr.execute()?;
            }
            Ok(changed)
        })();
        match res {
            Ok(changed) => {
                self.db.exec("COMMIT")?;
                Ok(changed)
            }
            Err(e) => {
                let _ = self.db.exec("ROLLBACK");
                Err(e)
            }
        }
    }

    // ---- Pages ----

    pub fn list_pages(&self, notebook_id: &str) -> Result<Vec<PageInfo>, String> {
        let mut stmt = self.db.prepare(
            "SELECT id, notebook_id, surface, template, width_pt, height_pt, updated_at, pdf_asset_id, pdf_page_index, right_margin_pt
             FROM pages
             WHERE notebook_id = ?1 AND is_deleted = 0
             ORDER BY order_rank ASC, id ASC",
        )?;
        stmt.bind_text(1, notebook_id)?;
        let mut out = Vec::new();
        while stmt.step()? {
            let pdf_page_index = if stmt.col_is_null(8) {
                None
            } else {
                Some(stmt.col_i64(8) as i32)
            };
            let page_index = out.len() as u32;
            out.push(PageInfo {
                id: stmt.col_text(0),
                notebook_id: stmt.col_text(1),
                page_index,
                surface: stmt.col_i64(2).max(0) as u32,
                template: stmt.col_i64(3).max(0) as u32,
                width_pt: stmt.col_f64(4) as f32,
                height_pt: stmt.col_f64(5) as f32,
                updated_at: stmt.col_i64(6),
                right_margin_pt: stmt.col_f64(9) as f32,
                pdf_asset_id: stmt.col_opt_text(7),
                pdf_page_index,
            });
        }
        Ok(out)
    }

    pub fn get_page_info(&self, page_id: &str) -> Result<Option<PageInfo>, String> {
        let mut stmt = self.db.prepare(
            "SELECT id, notebook_id, order_rank, surface, template, width_pt, height_pt, updated_at, pdf_asset_id, pdf_page_index, right_margin_pt
             FROM pages WHERE id = ?1 AND is_deleted = 0",
        )?;
        stmt.bind_text(1, page_id)?;
        if !stmt.step()? {
            return Ok(None);
        }
        let id = stmt.col_text(0);
        let notebook_id = stmt.col_text(1);
        let order_rank = stmt.col_text(2);
        let surface = stmt.col_i64(3).max(0) as u32;
        let template = stmt.col_i64(4).max(0) as u32;
        let width_pt = stmt.col_f64(5) as f32;
        let height_pt = stmt.col_f64(6) as f32;
        let updated_at = stmt.col_i64(7);
        let pdf_asset_id = stmt.col_opt_text(8);
        let pdf_page_index = if stmt.col_is_null(9) {
            None
        } else {
            Some(stmt.col_i64(9) as i32)
        };
        let right_margin_pt = stmt.col_f64(10) as f32;
        drop(stmt);

        let page_index = {
            let mut idx_stmt = self.db.prepare(
                "SELECT COUNT(*) FROM pages
                 WHERE notebook_id = ?1 AND is_deleted = 0
                   AND (order_rank < ?2 OR (order_rank = ?2 AND id < ?3))",
            )?;
            idx_stmt.bind_text(1, &notebook_id)?;
            idx_stmt.bind_text(2, &order_rank)?;
            idx_stmt.bind_text(3, &id)?;
            if idx_stmt.step()? {
                idx_stmt.col_i64(0).max(0) as u32
            } else {
                0
            }
        };

        Ok(Some(PageInfo {
            id,
            notebook_id,
            page_index,
            surface,
            template,
            width_pt,
            height_pt,
            updated_at,
            right_margin_pt,
            pdf_asset_id,
            pdf_page_index,
        }))
    }

    fn normalize_pdf_background(
        pdf_asset_id: Option<&str>,
        pdf_page_index: Option<i32>,
    ) -> (Option<String>, Option<i32>) {
        match (pdf_asset_id.filter(|s| !s.is_empty()), pdf_page_index) {
            (Some(id), Some(idx)) if idx >= 0 => (Some(id.to_string()), Some(idx)),
            _ => (None, None),
        }
    }

    pub fn add_page(
        &self,
        notebook_id: &str,
        surface: NotatorPaperSurface,
        template: NotatorPaperTemplate,
        width_pt: f32,
        height_pt: f32,
    ) -> Result<PageInfo, String> {
        self.add_page_with_pdf(notebook_id, surface, template, width_pt, height_pt, None, None)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn add_page_with_pdf(
        &self,
        notebook_id: &str,
        surface: NotatorPaperSurface,
        template: NotatorPaperTemplate,
        width_pt: f32,
        height_pt: f32,
        pdf_asset_id: Option<&str>,
        pdf_page_index: Option<i32>,
    ) -> Result<PageInfo, String> {
        let now = now_unix_sec();
        let now_ms = now_unix_ms() as i64;
        let w = if width_pt > 32.0 {
            width_pt
        } else {
            DEFAULT_PAGE_WIDTH_PT
        };
        let h = if height_pt > 32.0 {
            height_pt
        } else {
            DEFAULT_PAGE_HEIGHT_PT
        };
        let (norm_asset, norm_idx) = Self::normalize_pdf_background(pdf_asset_id, pdf_page_index);
        let (next_idx, last_rank) = {
            let mut stmt = self.db.prepare(
                "SELECT COUNT(*), MAX(order_rank) FROM pages WHERE notebook_id = ?1 AND is_deleted = 0",
            )?;
            stmt.bind_text(1, notebook_id)?;
            if stmt.step()? {
                (stmt.col_i64(0).max(0) as u32, stmt.col_opt_text(1))
            } else {
                (0, None)
            }
        };
        let order_rank = rank_after(last_rank.as_deref());

        let id = generate_id("pg");
        let mut stmt = self.db.prepare(
            "INSERT INTO pages (id, notebook_id, page_index, order_rank, surface, template, width_pt, height_pt, updated_at, updated_at_ms, strokes_blob, pdf_asset_id, pdf_page_index, is_deleted, sync_dirty, local_revision)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, 0, 1, 1)",
        )?;
        stmt.bind_text(1, &id)?;
        stmt.bind_text(2, notebook_id)?;
        stmt.bind_i64(3, next_idx as i64)?;
        stmt.bind_text(4, &order_rank)?;
        stmt.bind_i64(5, surface as i64)?;
        stmt.bind_i64(6, template as i64)?;
        stmt.bind_f64(7, w as f64)?;
        stmt.bind_f64(8, h as f64)?;
        stmt.bind_i64(9, now)?;
        stmt.bind_i64(10, now_ms)?;
        stmt.bind_blob(11, &[])?;
        stmt.bind_opt_text(12, norm_asset.as_deref())?;
        match norm_idx {
            Some(pi) => stmt.bind_i64(13, i64::from(pi))?,
            None => stmt.bind_null(13)?,
        }
        stmt.execute()?;

        self.touch_notebook(notebook_id, now)?;

        Ok(PageInfo {
            id,
            notebook_id: notebook_id.to_string(),
            page_index: next_idx,
            surface: surface as u32,
            template: template as u32,
            width_pt: w,
            height_pt: h,
            updated_at: now,
            pdf_asset_id: norm_asset,
            pdf_page_index: norm_idx,
            right_margin_pt: 0.0,
        })
    }

    pub fn set_page_pdf_background(
        &self,
        page_id: &str,
        pdf_asset_id: Option<&str>,
        pdf_page_index: Option<i32>,
    ) -> Result<bool, String> {
        let (norm_asset, norm_idx) = Self::normalize_pdf_background(pdf_asset_id, pdf_page_index);
        let now = now_unix_sec();
        let now_ms = now_unix_ms() as i64;
        let mut stmt = self.db.prepare(
            "UPDATE pages
             SET pdf_asset_id = ?1, pdf_page_index = ?2, updated_at = ?3, updated_at_ms = ?4,
                 sync_dirty = 1, local_revision = local_revision + 1
             WHERE id = ?5 AND is_deleted = 0",
        )?;
        stmt.bind_opt_text(1, norm_asset.as_deref())?;
        match norm_idx {
            Some(pi) => stmt.bind_i64(2, i64::from(pi))?,
            None => stmt.bind_null(2)?,
        }
        stmt.bind_i64(3, now)?;
        stmt.bind_i64(4, now_ms)?;
        stmt.bind_text(5, page_id)?;
        stmt.execute()?;
        let changed = self.db.changes() > 0;
        if changed && let Some(info) = self.get_page_info(page_id)? {
            self.touch_notebook(&info.notebook_id, now)?;
        }
        Ok(changed)
    }

    pub fn delete_page(&self, page_id: &str) -> Result<bool, String> {
        let Some(info) = self.get_page_info(page_id)? else {
            return Ok(false);
        };
        let now = now_unix_sec();
        let now_ms = now_unix_ms() as i64;
        // Soft-delete only this single page row; LexoRank ordering avoids renumbering sibling pages.
        let mut stmt = self.db.prepare(
            "UPDATE pages
             SET is_deleted = 1, deleted_at = ?1, updated_at = ?2, updated_at_ms = ?1,
                 sync_dirty = 1, local_revision = local_revision + 1
             WHERE id = ?3 AND is_deleted = 0",
        )?;
        stmt.bind_i64(1, now_ms)?;
        stmt.bind_i64(2, now)?;
        stmt.bind_text(3, page_id)?;
        stmt.execute()?;
        let deleted = self.db.changes() > 0;
        if deleted {
            self.touch_notebook(&info.notebook_id, now)?;
        }
        Ok(deleted)
    }

    pub fn extend_right_margin(&self, page_id: &str, margin_pt: f32) -> Result<bool, String> {
        if !margin_pt.is_finite() || margin_pt <= 0.0 {
            return Err("invalid margin width".into());
        }
        let now = now_unix_sec();
        let now_ms = now_unix_ms() as i64;
        // Never shrink over existing ink. Keep the media box portable at 1 PDF unit per point.
        let mut stmt = self.db.prepare(
            "UPDATE pages
             SET right_margin_pt = ?1, updated_at = ?2, updated_at_ms = ?3,
                 sync_dirty = 1, local_revision = local_revision + 1
             WHERE id = ?4 AND is_deleted = 0 AND right_margin_pt < ?1 AND width_pt + ?1 <= 14400",
        )?;
        stmt.bind_f64(1, margin_pt as f64)?;
        stmt.bind_i64(2, now)?;
        stmt.bind_i64(3, now_ms)?;
        stmt.bind_text(4, page_id)?;
        stmt.execute()?;
        let changed = self.db.changes() > 0;
        if changed && let Some(info) = self.get_page_info(page_id)? {
            let _ = self.clear_auto_blank(&info.notebook_id);
        }
        Ok(changed)
    }

    pub fn set_notebook_appearance(
        &self,
        notebook_id: &str,
        surface: Option<NotatorPaperSurface>,
        template: Option<NotatorPaperTemplate>,
    ) -> Result<bool, String> {
        if surface.is_none() && template.is_none() {
            return Ok(false);
        }
        // One atomic edit, preserving the other setting on mixed-paper notebooks.
        let mut stmt = self.db.prepare(
            "UPDATE pages SET surface = COALESCE(?1, surface), template = COALESCE(?2, template),
             updated_at = ?3, updated_at_ms = ?5, sync_dirty = 1, local_revision = local_revision + 1
             WHERE notebook_id = ?4 AND is_deleted = 0",
        )?;
        match surface {
            Some(value) => stmt.bind_i64(1, value as i64)?,
            None => stmt.bind_null(1)?,
        }
        match template {
            Some(value) => stmt.bind_i64(2, value as i64)?,
            None => stmt.bind_null(2)?,
        }
        stmt.bind_i64(3, now_unix_sec())?;
        stmt.bind_text(4, notebook_id)?;
        stmt.bind_i64(5, now_unix_ms() as i64)?;
        stmt.execute()?;
        let changed = self.db.changes() > 0;
        if changed {
            let _ = self.clear_auto_blank(notebook_id);
        }
        Ok(changed)
    }

    pub fn set_page_appearance(
        &self,
        page_id: &str,
        surface: NotatorPaperSurface,
        template: NotatorPaperTemplate,
    ) -> Result<bool, String> {
        let now = now_unix_sec();
        let now_ms = now_unix_ms() as i64;
        let mut stmt = self.db.prepare(
            "UPDATE pages
             SET surface = ?1, template = ?2, updated_at = ?3, updated_at_ms = ?4,
                 sync_dirty = 1, local_revision = local_revision + 1
             WHERE id = ?5 AND is_deleted = 0",
        )?;
        stmt.bind_i64(1, surface as i64)?;
        stmt.bind_i64(2, template as i64)?;
        stmt.bind_i64(3, now)?;
        stmt.bind_i64(4, now_ms)?;
        stmt.bind_text(5, page_id)?;
        stmt.execute()?;
        let changed = self.db.changes() > 0;
        if changed && let Some(info) = self.get_page_info(page_id)? {
            let _ = self.clear_auto_blank(&info.notebook_id);
        }
        Ok(changed)
    }

    pub fn load_page_blob(&self, page_id: &str) -> Result<Vec<u8>, String> {
        let mut stmt = self
            .db
            .prepare("SELECT strokes_blob FROM pages WHERE id = ?1 AND is_deleted = 0")?;
        stmt.bind_text(1, page_id)?;
        if stmt.step()? {
            Ok(stmt.col_blob(0))
        } else {
            Err("page not found".into())
        }
    }

    pub fn save_page_blob(&self, page_id: &str, blob: &[u8]) -> Result<bool, String> {
        save_page_blob_on_db(&self.db, page_id, blob, now_unix_sec())
    }

    pub(crate) fn save_page_blob_checked(
        &self,
        page_id: &str,
        blob: &[u8],
        expected_base_blob_hash: Option<&str>,
    ) -> Result<PageSaveOutcome, String> {
        save_page_blob_checked_on_db(&self.db, page_id, blob, now_unix_sec(), expected_base_blob_hash)
    }

    fn clear_auto_blank(&self, notebook_id: &str) -> Result<(), String> {
        let mut stmt = self.db.prepare(
            "UPDATE notebooks SET is_auto_blank = 0 WHERE id = ?1 AND is_auto_blank = 1",
        )?;
        stmt.bind_text(1, notebook_id)?;
        stmt.execute()
    }

    fn touch_notebook(&self, notebook_id: &str, now: i64) -> Result<(), String> {
        let now_ms = now_unix_ms() as i64;
        let mut stmt = self.db.prepare(
            "UPDATE notebooks
             SET updated_at = ?1, updated_at_ms = MAX(updated_at_ms, ?2), is_auto_blank = 0,
                 sync_dirty = 1, local_revision = local_revision + 1
             WHERE id = ?3 AND is_deleted = 0",
        )?;
        stmt.bind_i64(1, now)?;
        stmt.bind_i64(2, now_ms)?;
        stmt.bind_text(3, notebook_id)?;
        stmt.execute()?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn library_summaries_match_page_order_and_keep_all_live_tags_when_filtered() {
        let store = Storage::open(":memory:").unwrap();
        store.db.exec(
            "INSERT INTO notebooks(id, title, is_pinned, created_at, updated_at, updated_at_ms) VALUES
                ('a', 'Lecture A', 1, 1, 1, 1000),
                ('b', 'Lecture B', 0, 1, 2, 2000),
                ('c', 'Other', 0, 1, 2, 2001),
                ('d', 'Tied', 0, 1, 2, 2001);
             INSERT INTO pages(id, notebook_id, page_index, order_rank, updated_at, is_deleted,
                               surface, template, width_pt, height_pt) VALUES
                ('old', 'a', 0, 'A', 1, 1, 0, 0, 100, 200),
                ('last', 'a', 1, 'C', 1, 0, 0, 0, 200, 300),
                ('second', 'a', 2, 'B', 1, 0, 0, 0, 300, 400),
                ('first', 'a', 3, 'B', 1, 0, 2, 3, 800, 600),
                ('gone', 'b', 0, 'A', 1, 1, 0, 0, 500, 600);
             INSERT INTO tags(id, name, is_deleted) VALUES
                ('1', 'Zoo', 0), ('2', 'art', 0), ('3', 'Gone', 1), ('4', 'Removed', 0);
             INSERT INTO notebook_tags(notebook_id, tag_id, is_deleted) VALUES
                ('a', '1', 0), ('a', '2', 0), ('a', '3', 0), ('a', '4', 1), ('b', '1', 1),
                ('c', '1', 0), ('c', '2', 0), ('d', '2', 0);",
        ).unwrap();

        let all = store.list_notebooks(None, None, false, None).unwrap();
        assert_eq!(
            all.iter().map(|n| n.id.as_str()).collect::<Vec<_>>(),
            ["a", "c", "d", "b"]
        );
        for summary in &all {
            let detail = store.get_notebook(&summary.id).unwrap().unwrap();
            let mut expected = serde_json::to_value(detail).unwrap();
            expected.as_object_mut().unwrap().remove("pages");
            assert_eq!(serde_json::to_value(summary).unwrap(), expected);
        }
        let filtered = store
            .list_notebooks(None, Some("1"), false, Some(" LECTURE "))
            .unwrap();
        assert_eq!(filtered.len(), 1);
        let note = &filtered[0];
        assert_eq!(note.page_count, 3);
        assert_eq!(note.first_page_id, "first");
        assert_eq!(
            note.tags
                .iter()
                .map(|t| t.name.as_str())
                .collect::<Vec<_>>(),
            ["art", "Zoo"]
        );
    }

    #[test]
    fn sqlite_wal_persistence_and_library_crud_roundtrip() {
        let dir = std::env::temp_dir().join(format!("notator_wal_test_{}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let db_path = dir.join("test.sqlite");
        let _ = std::fs::remove_file(&db_path);
        let db_str = db_path.to_str().unwrap();

        let page_id: String;
        let nb_id: String;
        {
            let store = Storage::open(db_str).expect("open wal db");
            assert_eq!(store.journal_mode().unwrap().to_lowercase(), "wal");

            let folder = store.create_folder("Research").unwrap();
            let tag = store.create_tag("physics").unwrap();
            let nb = store
                .create_notebook(
                    "Quantum Notes",
                    Some(&folder.id),
                    NotatorPaperSurface::WarmAlabaster,
                    NotatorPaperTemplate::Dotted5mm,
                )
                .unwrap();
            nb_id = nb.id.clone();
            page_id = nb.first_page_id.clone();
            store.add_notebook_tag(&nb.id, &tag.id).unwrap();
            store.set_notebook_pinned(&nb.id, true).unwrap();
            store.save_page_blob(&page_id, b"NTR1dummy").unwrap();

            let listed = store
                .list_notebooks(Some(&folder.id), Some(&tag.id), true, Some("quantum"))
                .unwrap();
            assert_eq!(listed.len(), 1);
            assert_eq!(listed[0].tags.len(), 1);

            let dup = store.duplicate_notebook(&nb.id).unwrap();
            assert_eq!(dup.title, "Quantum Notes Copy");
        }

        // Reopen DB from disk to prove WAL persistence.
        {
            let store = Storage::open(db_str).expect("reopen wal db");
            let detail = store.get_notebook(&nb_id).unwrap().expect("notebook exists");
            assert!(detail.is_pinned);
            assert_eq!(detail.pages.len(), 1);
            let blob = store.load_page_blob(&page_id).unwrap();
            assert_eq!(blob, b"NTR1dummy");
        }

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn notebook_paper_edit_is_atomic_and_scoped() {
        use NotatorPaperSurface::{PurePaper, Sepia};
        use NotatorPaperTemplate::{Blank, Dotted5mm, Grid5mm};

        let store = Storage::open(":memory:").unwrap();
        let nb = store
            .create_notebook("Exam", None, PurePaper, Blank)
            .unwrap();
        let other = store.create_notebook("Other", None, Sepia, Blank).unwrap();
        let page = store
            .add_page_with_pdf(&nb.id, Sepia, Dotted5mm, 612.0, 792.0, Some("pdf"), Some(1))
            .unwrap();
        store.save_page_blob(&page.id, b"ink").unwrap();
        store
            .db
            .exec(
                "CREATE TRIGGER reject_paper BEFORE UPDATE OF template ON pages
             WHEN OLD.page_index = 1 BEGIN SELECT RAISE(ABORT, 'read only'); END;",
            )
            .unwrap();
        assert!(
            store
                .set_notebook_appearance(&nb.id, None, Some(Grid5mm))
                .is_err()
        );
        let info = |id| store.get_page_info(id).unwrap().unwrap();
        assert_eq!(info(&nb.first_page_id).template, Blank as u32);
        store.db.exec("DROP TRIGGER reject_paper").unwrap();
        assert!(
            store
                .set_notebook_appearance(&nb.id, None, Some(Grid5mm))
                .unwrap()
        );
        assert_eq!(info(&nb.first_page_id).template, Grid5mm as u32);
        assert_eq!(info(&nb.first_page_id).surface, PurePaper as u32);
        let updated = info(&page.id);
        assert_eq!(updated.surface, Sepia as u32);
        assert_eq!(updated.template, Grid5mm as u32);
        assert_eq!(updated.pdf_asset_id.as_deref(), Some("pdf"));
        assert_eq!(updated.pdf_page_index, Some(1));
        assert_eq!(store.load_page_blob(&page.id).unwrap(), b"ink");
        assert_eq!(info(&other.first_page_id).template, Blank as u32);
    }

    #[test]
    fn pdf_background_migration_and_metadata_roundtrip() {
        let dir = std::env::temp_dir().join(format!("notator_pdf_mig_test_{}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        let db_path = dir.join("legacy.sqlite");
        let _ = std::fs::remove_file(&db_path);
        let db_str = db_path.to_str().unwrap();

        // 1. Seed a legacy schema without pdf_asset_id / pdf_page_index columns.
        {
            let raw = SqliteDb::open(db_str).unwrap();
            raw.exec(
                "CREATE TABLE folders (id TEXT PRIMARY KEY, name TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
                 CREATE TABLE tags (id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE);
                 CREATE TABLE notebooks (id TEXT PRIMARY KEY, title TEXT NOT NULL, folder_id TEXT NULL, is_pinned INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
                 CREATE TABLE notebook_tags (notebook_id TEXT NOT NULL, tag_id TEXT NOT NULL, PRIMARY KEY (notebook_id, tag_id));
                 CREATE TABLE pages (id TEXT PRIMARY KEY, notebook_id TEXT NOT NULL, page_index INTEGER NOT NULL, surface INTEGER NOT NULL DEFAULT 0, template INTEGER NOT NULL DEFAULT 1, width_pt REAL NOT NULL DEFAULT 612.0, height_pt REAL NOT NULL DEFAULT 792.0, updated_at INTEGER NOT NULL, strokes_blob BLOB NOT NULL DEFAULT X'');
                 INSERT INTO notebooks VALUES ('nb_old', 'Legacy', NULL, 0, 1, 1);
                 INSERT INTO pages VALUES ('pg_old', 'nb_old', 0, 0, 1, 612.0, 792.0, 1, X'');",
            )
            .unwrap();
        }

        // 2. Opening with Storage::open migrates idempotently and preserves legacy rows.
        let store = Storage::open(db_str).expect("migrate legacy db");
        let old_info = store.get_page_info("pg_old").unwrap().unwrap();
        assert_eq!(old_info.pdf_asset_id, None);
        assert_eq!(old_info.pdf_page_index, None);
        assert_eq!(old_info.right_margin_pt, 0.0);

        // 3. Add a PDF-backed page & mutate background metadata.
        let pdf_pg = store
            .add_page_with_pdf(
                "nb_old",
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
                595.0,
                842.0,
                Some("asset_abc"),
                Some(3),
            )
            .unwrap();
        assert_eq!(pdf_pg.pdf_asset_id.as_deref(), Some("asset_abc"));
        assert_eq!(pdf_pg.pdf_page_index, Some(3));
        assert!(store.extend_right_margin(&pdf_pg.id, 300.0).unwrap());
        assert!(store.extend_right_margin(&pdf_pg.id, 600.0).unwrap());
        assert!(!store.extend_right_margin(&pdf_pg.id, 200.0).unwrap());
        assert!(!store.extend_right_margin(&pdf_pg.id, 14400.0).unwrap());
        assert!(store.extend_right_margin(&pdf_pg.id, f32::NAN).is_err());

        assert!(
            store
                .set_page_pdf_background("pg_old", Some("asset_xyz"), Some(0))
                .unwrap()
        );
        let detail = store.get_notebook("nb_old").unwrap().unwrap();
        assert_eq!(detail.pages.len(), 2);
        assert_eq!(detail.pages[0].pdf_asset_id.as_deref(), Some("asset_xyz"));
        assert_eq!(detail.pages[0].pdf_page_index, Some(0));
        assert_eq!(detail.pages[1].pdf_asset_id.as_deref(), Some("asset_abc"));
        assert_eq!(detail.pages[1].pdf_page_index, Some(3));

        // 4. Duplicate notebook preserves PDF metadata on all pages.
        let dup = store.duplicate_notebook("nb_old").unwrap();
        let dup_detail = store.get_notebook(&dup.id).unwrap().unwrap();
        assert_eq!(dup_detail.pages.len(), 2);
        assert_eq!(dup_detail.pages[0].pdf_asset_id.as_deref(), Some("asset_xyz"));
        assert_eq!(dup_detail.pages[0].pdf_page_index, Some(0));
        assert_eq!(dup_detail.pages[1].pdf_asset_id.as_deref(), Some("asset_abc"));
        assert_eq!(dup_detail.pages[1].pdf_page_index, Some(3));
        assert_eq!(dup_detail.pages[1].right_margin_pt, 600.0);

        // 5. Clearing PDF background sets both fields to None.
        assert!(store.set_page_pdf_background("pg_old", None, Some(-1)).unwrap());
        let cleared = store.get_page_info("pg_old").unwrap().unwrap();
        assert_eq!(cleared.pdf_asset_id, None);
        assert_eq!(cleared.pdf_page_index, None);

        drop(store);
        // 6. Second open is a clean idempotent no-op.
        let store2 = Storage::open(db_str).expect("reopen migrated db");
        let p2 = store2.get_page_info(&pdf_pg.id).unwrap().unwrap();
        assert_eq!(p2.pdf_asset_id.as_deref(), Some("asset_abc"));
        assert_eq!(p2.pdf_page_index, Some(3));
        assert_eq!(p2.width_pt, 595.0);
        assert_eq!(p2.right_margin_pt, 600.0);
        drop(store2);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn save_page_blob_updates_page_and_notebook_timestamps_atomically() {
        let dir = std::env::temp_dir().join(format!(
            "notator_atomic_ts_test_{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let db_path = dir.join("atomic.sqlite");
        let _ = std::fs::remove_file(&db_path);
        let db_str = db_path.to_str().unwrap();

        let store = Storage::open(db_str).unwrap();
        let nb = store
            .create_notebook(
                "Atomic",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Dotted5mm,
            )
            .unwrap();
        let page_id = nb.first_page_id.clone();

        // Backdate both rows so the atomic save visibly advances them together.
        store
            .db
            .exec("UPDATE pages SET updated_at = 1000; UPDATE notebooks SET updated_at = 1000;")
            .unwrap();

        assert!(store.save_page_blob(&page_id, b"v1_payload").unwrap());
        let page_after = store.get_page_info(&page_id).unwrap().unwrap();
        let nb_after = store.get_notebook(&nb.id).unwrap().unwrap();
        assert!(page_after.updated_at > 1000);
        assert_eq!(page_after.updated_at, nb_after.updated_at);
        assert_eq!(store.load_page_blob(&page_id).unwrap(), b"v1_payload");

        // Force the notebook timestamp update to fail and verify the entire transaction rolls back.
        store
            .db
            .exec(
                "CREATE TRIGGER fail_nb_ts BEFORE UPDATE ON notebooks
                 BEGIN
                     SELECT RAISE(ABORT, 'simulated notebook timestamp failure');
                 END;",
            )
            .unwrap();

        let err = store.save_page_blob(&page_id, b"v2_must_rollback").unwrap_err();
        assert!(err.contains("simulated notebook timestamp failure"));
        assert_eq!(store.load_page_blob(&page_id).unwrap(), b"v1_payload");
        assert_eq!(
            store.get_page_info(&page_id).unwrap().unwrap().updated_at,
            page_after.updated_at
        );

        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn user_version_migration_creates_backup_and_guards_future_versions() {
        let dir = std::env::temp_dir().join(format!(
            "notator_mig_backup_test_{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        let _ = std::fs::create_dir_all(&dir);
        let db_path = dir.join("notator.sqlite");
        let db_str = db_path.to_str().unwrap();

        // 1. Create a legacy v0 DB with existing user data.
        {
            let raw = SqliteDb::open(db_str).unwrap();
            raw.exec(
                "CREATE TABLE folders (id TEXT PRIMARY KEY, name TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
                 CREATE TABLE tags (id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE);
                 CREATE TABLE notebooks (id TEXT PRIMARY KEY, title TEXT NOT NULL, folder_id TEXT NULL, is_pinned INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
                 CREATE TABLE notebook_tags (notebook_id TEXT NOT NULL, tag_id TEXT NOT NULL, PRIMARY KEY (notebook_id, tag_id));
                 CREATE TABLE pages (id TEXT PRIMARY KEY, notebook_id TEXT NOT NULL, page_index INTEGER NOT NULL, surface INTEGER NOT NULL DEFAULT 0, template INTEGER NOT NULL DEFAULT 1, width_pt REAL NOT NULL DEFAULT 612.0, height_pt REAL NOT NULL DEFAULT 792.0, updated_at INTEGER NOT NULL, strokes_blob BLOB NOT NULL DEFAULT X'');
                 INSERT INTO notebooks VALUES ('nb_1', 'Pre-Mig', NULL, 0, 1, 1);
                 INSERT INTO pages VALUES ('pg_1', 'nb_1', 0, 0, 1, 612.0, 792.0, 1, X'deadbeef');",
            )
            .unwrap();
        }

        // 2. Opening upgrades schema to CURRENT_SCHEMA_VERSION and snapshots a pre-migration backup.
        let store = Storage::open(db_str).expect("migrate v0 to v1");
        assert_eq!(store.schema_version().unwrap(), CURRENT_SCHEMA_VERSION);
        assert_eq!(store.load_page_blob("pg_1").unwrap(), vec![0xde, 0xad, 0xbe, 0xef]);

        let backup_dir = dir.join("Backups");
        let backups: Vec<_> = std::fs::read_dir(&backup_dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_str().is_some_and(|n| n.ends_with(".sqlite")))
            .collect();
        assert_eq!(backups.len(), 1);

        // 3. Checkpoint succeeds and empties/truncates WAL cleanly.
        store.checkpoint_wal().expect("checkpoint wal");
        drop(store);

        // 4. Newer schema version is rejected instead of silently corrupting data.
        {
            let raw = SqliteDb::open(db_str).unwrap();
            raw.exec(&format!("PRAGMA user_version = {};", CURRENT_SCHEMA_VERSION + 1))
                .unwrap();
        }
        let err = Storage::open(db_str).err().expect("newer schema must error");
        assert!(err.contains("newer than supported"));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn referenced_pdf_assets_tracks_duplicates_and_deletes() {
        let store = Storage::open(":memory:").unwrap();
        let nb = store
            .create_notebook(
                "PDF Test",
                None,
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        assert!(store.referenced_pdf_asset_ids().unwrap().is_empty());

        store
            .set_page_pdf_background(&nb.first_page_id, Some("pdf_alpha"), Some(0))
            .unwrap();
        store
            .add_page_with_pdf(
                &nb.id,
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
                612.0,
                792.0,
                Some("pdf_beta"),
                Some(1),
            )
            .unwrap();
        assert_eq!(
            store.referenced_pdf_asset_ids().unwrap(),
            vec!["pdf_alpha".to_string(), "pdf_beta".to_string()]
        );

        let dup = store.duplicate_notebook(&nb.id).unwrap();
        store.delete_notebook(&nb.id).unwrap();
        // Still referenced by the duplicate notebook!
        assert_eq!(
            store.referenced_pdf_asset_ids().unwrap(),
            vec!["pdf_alpha".to_string(), "pdf_beta".to_string()]
        );

        store.delete_notebook(&dup.id).unwrap();
        assert!(store.referenced_pdf_asset_ids().unwrap().is_empty());
    }

    #[test]
    fn migration_v1_to_v2_canonicalizes_legacy_case_variant_tags() {
        let dir = std::env::temp_dir().join(format!(
            "notator_case_tag_mig_{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        let _ = std::fs::create_dir_all(&dir);
        let db_path = dir.join("legacy.sqlite");
        let db_str = db_path.to_str().unwrap();

        {
            let raw = SqliteDb::open(db_str).unwrap();
            raw.exec(
                "CREATE TABLE folders (id TEXT PRIMARY KEY, name TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
                 CREATE TABLE tags (id TEXT PRIMARY KEY, name TEXT NOT NULL UNIQUE);
                 CREATE TABLE notebooks (id TEXT PRIMARY KEY, title TEXT NOT NULL, folder_id TEXT NULL, is_pinned INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);
                 CREATE TABLE notebook_tags (notebook_id TEXT NOT NULL, tag_id TEXT NOT NULL, PRIMARY KEY (notebook_id, tag_id));
                 CREATE TABLE pages (id TEXT PRIMARY KEY, notebook_id TEXT NOT NULL, page_index INTEGER NOT NULL, surface INTEGER NOT NULL DEFAULT 0, template INTEGER NOT NULL DEFAULT 1, width_pt REAL NOT NULL DEFAULT 612.0, height_pt REAL NOT NULL DEFAULT 792.0, updated_at INTEGER NOT NULL, strokes_blob BLOB NOT NULL DEFAULT X'', pdf_asset_id TEXT NULL, pdf_page_index INTEGER NULL, right_margin_pt REAL NOT NULL DEFAULT 0.0);
                 INSERT INTO notebooks VALUES ('nb_1', 'Algebra', NULL, 0, 1, 1);
                 INSERT INTO notebooks VALUES ('nb_2', 'Geometry', NULL, 0, 1, 1);
                 INSERT INTO tags VALUES ('tag_a', 'Math');
                 INSERT INTO tags VALUES ('tag_b', 'math');
                 INSERT INTO notebook_tags VALUES ('nb_1', 'tag_a');
                 INSERT INTO notebook_tags VALUES ('nb_2', 'tag_b');
                 INSERT INTO pages VALUES ('pg_1', 'nb_1', 0, 0, 1, 612.0, 792.0, 1, X'', NULL, NULL, 0.0);
                 PRAGMA user_version = 1;",
            )
            .unwrap();
        }

        let store = Storage::open(db_str).expect("case-variant tags should migrate cleanly");
        assert_eq!(store.schema_version().unwrap(), CURRENT_SCHEMA_VERSION);
        let tags = store.list_tags().unwrap();
        assert_eq!(tags.len(), 1);
        assert_eq!(tags[0].id, "tag_a");

        let nb1 = store.get_notebook("nb_1").unwrap().unwrap();
        let nb2 = store.get_notebook("nb_2").unwrap().unwrap();
        assert_eq!(nb1.tags.len(), 1);
        assert_eq!(nb2.tags.len(), 1);
        assert_eq!(nb1.tags[0].id, "tag_a");
        assert_eq!(nb2.tags[0].id, "tag_a");

        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
