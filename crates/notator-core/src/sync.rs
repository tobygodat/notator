//! Deterministic CloudKit sync state machine, LexoRank page ordering, SHA-256 hashing,
//! out-of-order staging, canonical tag merging, and Zero-Loss Conflict Copy resolution.

use std::collections::BTreeSet;

use serde::{Deserialize, Serialize};

use crate::storage::{Storage, generate_id, now_unix_ms, now_unix_sec};

// ============================================================================
// Pure-Rust FIPS 180-4 SHA-256 (matches Swift CryptoKit.SHA256 byte-for-byte)
// ============================================================================

const SHA256_K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
    0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
    0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
    0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
    0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
    0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
    0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
    0xc67178f2,
];

pub fn sha256_hex(data: &[u8]) -> String {
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];

    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut padded = Vec::with_capacity((data.len() + 9 + 63) & !63);
    padded.extend_from_slice(data);
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    let mut w = [0u32; 64];
    for chunk in padded.as_chunks::<64>().0 {
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[i * 4],
                chunk[i * 4 + 1],
                chunk[i * 4 + 2],
                chunk[i * 4 + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }

        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(SHA256_K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }

        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }

    let mut out = String::with_capacity(64);
    for word in h {
        use std::fmt::Write;
        let _ = write!(&mut out, "{word:08x}");
    }
    out
}

// ============================================================================
// Lexicographic Fractional Page Ordering (Hex LexoRank)
// ============================================================================

pub fn rank_from_index(idx: u32) -> String {
    let step = u64::from(idx).saturating_add(1).saturating_mul(0x1000);
    if step <= u64::from(u32::MAX) {
        format!("{step:08x}")
    } else {
        format!("ffffffff{:08x}", idx)
    }
}

pub fn rank_after(last: Option<&str>) -> String {
    let Some(last) = last.filter(|s| !s.is_empty()) else {
        return rank_from_index(0);
    };
    if last.len() >= 8
        && let Ok(prefix) = u32::from_str_radix(&last[..8], 16)
        && prefix < 0xffff_e000
    {
        let next = (prefix & !0x0fff).saturating_add(0x1000);
        let candidate = format!("{next:08x}");
        if candidate.as_str() > last {
            return candidate;
        }
    }
    let mut extended = String::with_capacity(last.len() + 1);
    extended.push_str(last);
    extended.push('8');
    extended
}

fn hex_nibble(b: u8) -> u8 {
    match b {
        b'0'..=b'9' => b - b'0',
        b'a'..=b'f' => 10 + (b - b'a'),
        b'A'..=b'F' => 10 + (b - b'A'),
        _ => 0,
    }
}

fn nibble_to_hex(n: u8) -> char {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    DIGITS[(n & 0x0f) as usize] as char
}

/// Computes a lexicographic rank strictly between `a` and `b` (or after `a` if `b` is `None`).
pub fn rank_between(a: &str, b: Option<&str>) -> String {
    let Some(b) = b.filter(|s| !s.is_empty()) else {
        return rank_after(Some(a));
    };
    if a >= b {
        return rank_after(Some(a));
    }

    let len = a.len().max(b.len());
    let mut da = vec![0u8; len];
    let mut db = vec![0u8; len];
    for (i, ch) in a.bytes().enumerate() {
        da[i] = hex_nibble(ch);
    }
    for (i, ch) in b.bytes().enumerate() {
        db[i] = hex_nibble(ch);
    }

    // Arbitrary-precision base-16 (da + db) / 2.
    let mut sum = vec![0u8; len + 1];
    let mut carry = 0u8;
    for i in (0..len).rev() {
        let s = da[i] + db[i] + carry;
        sum[i + 1] = s & 0x0f;
        carry = s >> 4;
    }
    sum[0] = carry;

    let mut mid = vec![0u8; len];
    let mut rem = sum[0];
    for i in 0..len {
        let cur = (rem << 4) | sum[i + 1];
        mid[i] = cur >> 1;
        rem = cur & 1;
    }

    let candidate: String = mid.iter().map(|&n| nibble_to_hex(n)).collect();
    let trimmed = candidate.trim_end_matches('0');
    let chosen = if trimmed.len() >= 8 && trimmed > a && trimmed < b {
        trimmed.to_string()
    } else if candidate.as_str() > a && candidate.as_str() < b {
        candidate
    } else {
        // Adjacent at current precision: extend `a` with '8' (strictly between a0... and b).
        let mut out = String::with_capacity(a.len() + 2);
        out.push_str(a);
        while out.len() < len {
            out.push('0');
        }
        out.push('8');
        out
    };
    debug_assert!(chosen.as_str() > a && chosen.as_str() < b);
    chosen
}

// ============================================================================
// Sync Wire Models (C ABI JSON <-> Swift CKSyncEngine)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingSyncChange {
    pub record_type: String,
    pub record_id: String,
    pub is_deleted: bool,
    pub local_revision: u64,
    pub payload_json: String,
    pub has_blob: bool,
    pub blob_hash: Option<String>,
    pub has_system_fields: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RemoteSyncChange {
    pub record_type: String,
    pub record_id: String,
    pub is_deleted: bool,
    #[serde(default)]
    pub payload_json: String,
    #[serde(default)]
    pub blob_index: Option<usize>,
    #[serde(default)]
    pub system_fields_index: Option<usize>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SyncApplySummary {
    pub affected_notebook_ids: Vec<String>,
    pub affected_page_ids: Vec<String>,
    pub affected_scratch_notebook_ids: Vec<String>,
    pub conflict_copy_page_ids: Vec<String>,
    pub replaced_auto_blank_notebook_id: Option<String>,
    pub deferred_count: u32,
    pub library_changed: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PdfAssetRecord {
    pub asset_id: String,
    pub sha256: String,
    pub byte_size: i64,
    pub page_count: i32,
    pub local_state: i32,
    pub created_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScratchSheetInfo {
    pub notebook_id: String,
    pub width_pt: f32,
    pub height_pt: f32,
    pub strokes_hash: String,
    pub updated_at: i64,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct FolderPayload {
    name: String,
    created_at: i64,
    updated_at: i64,
    #[serde(default)]
    updated_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct TagPayload {
    name: String,
    #[serde(default)]
    normalized_name: String,
    #[serde(default)]
    updated_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PdfAssetPayload {
    sha256: String,
    byte_size: i64,
    page_count: i32,
    created_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct NotebookPayload {
    title: String,
    folder_id: Option<String>,
    is_pinned: bool,
    created_at: i64,
    updated_at: i64,
    #[serde(default)]
    updated_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct NotebookTagPayload {
    notebook_id: String,
    tag_id: String,
    #[serde(default)]
    updated_at_ms: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct PagePayload {
    notebook_id: String,
    order_rank: String,
    surface: u32,
    template: u32,
    width_pt: f32,
    height_pt: f32,
    #[serde(default)]
    right_margin_pt: f32,
    #[serde(default)]
    pdf_asset_id: Option<String>,
    #[serde(default)]
    pdf_page_index: Option<i32>,
    updated_at: i64,
    #[serde(default)]
    updated_at_ms: i64,
    #[serde(default)]
    strokes_hash: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct ScratchSheetPayload {
    notebook_id: String,
    width_pt: f32,
    height_pt: f32,
    updated_at: i64,
    #[serde(default)]
    updated_at_ms: i64,
    #[serde(default)]
    strokes_hash: String,
}

pub fn make_notebook_tag_record_id(notebook_id: &str, tag_id: &str) -> String {
    format!("nt_{notebook_id}__{tag_id}")
}

pub fn parse_notebook_tag_record_id(record_id: &str) -> Option<(String, String)> {
    let rest = record_id.strip_prefix("nt_")?;
    let (nb, tag) = rest.split_once("__")?;
    if nb.is_empty() || tag.is_empty() {
        return None;
    }
    Some((nb.to_string(), tag.to_string()))
}

fn record_type_priority(record_type: &str) -> u8 {
    match record_type {
        "Folder" => 0,
        "Tag" => 1,
        "PDFAsset" => 2,
        "Notebook" => 3,
        "NotebookTag" => 4,
        "Page" => 5,
        "ScratchSheet" => 6,
        _ => 7,
    }
}

fn table_and_pk_for_record<'a>(
    record_type: &str,
    record_id: &'a str,
) -> Result<(&'static str, &'static str, &'a str), String> {
    match record_type {
        "Folder" => Ok(("folders", "id", record_id)),
        "Tag" => Ok(("tags", "id", record_id)),
        "PDFAsset" => Ok(("pdf_assets", "asset_id", record_id)),
        "Notebook" => Ok(("notebooks", "id", record_id)),
        "Page" => Ok(("pages", "id", record_id)),
        "ScratchSheet" => {
            let nb_id = record_id.strip_prefix("scr_").unwrap_or(record_id);
            Ok(("scratch_sheets", "notebook_id", nb_id))
        }
        _ => Err(format!("unsupported sync record_type: {record_type}")),
    }
}

impl Storage {
    // ---- Sync State Key-Value Store ----

    pub fn sync_set_state(&self, key: &str, value: &[u8]) -> Result<(), String> {
        let mut stmt = self.db.prepare(
            "INSERT INTO sync_state (key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        )?;
        stmt.bind_text(1, key)?;
        stmt.bind_blob(2, value)?;
        stmt.execute()
    }

    pub fn sync_get_state(&self, key: &str) -> Result<Option<Vec<u8>>, String> {
        let mut stmt = self
            .db
            .prepare("SELECT value FROM sync_state WHERE key = ?1")?;
        stmt.bind_text(1, key)?;
        if stmt.step()? {
            Ok(Some(stmt.col_blob(0)))
        } else {
            Ok(None)
        }
    }

    pub fn set_notebook_auto_blank(&self, notebook_id: &str, is_auto_blank: bool) -> Result<bool, String> {
        let mut stmt = self
            .db
            .prepare("UPDATE notebooks SET is_auto_blank = ?1 WHERE id = ?2 AND is_deleted = 0")?;
        stmt.bind_i64(1, i64::from(is_auto_blank))?;
        stmt.bind_text(2, notebook_id)?;
        stmt.execute()?;
        Ok(self.db.changes() > 0)
    }

    // ---- PDF Asset Tracking ----

    pub fn upsert_pdf_asset(
        &self,
        asset_id: &str,
        sha256: &str,
        byte_size: i64,
        page_count: i32,
        local_state: i32,
    ) -> Result<(), String> {
        let now = now_unix_sec();
        let mut stmt = self.db.prepare(
            "INSERT INTO pdf_assets (asset_id, sha256, byte_size, page_count, local_state, sync_dirty, is_deleted, deleted_at, local_revision, created_at, last_accessed_at)
             VALUES (?1, ?2, ?3, ?4, ?5, 1, 0, NULL, 1, ?6, ?6)
             ON CONFLICT(asset_id) DO UPDATE SET
                sha256 = excluded.sha256,
                byte_size = CASE WHEN excluded.byte_size > 0 THEN excluded.byte_size ELSE pdf_assets.byte_size END,
                page_count = CASE WHEN excluded.page_count > 0 THEN excluded.page_count ELSE pdf_assets.page_count END,
                local_state = MAX(pdf_assets.local_state, excluded.local_state),
                is_deleted = 0,
                deleted_at = NULL,
                last_accessed_at = excluded.last_accessed_at",
        )?;
        stmt.bind_text(1, asset_id)?;
        stmt.bind_text(2, sha256)?;
        stmt.bind_i64(3, byte_size)?;
        stmt.bind_i64(4, i64::from(page_count))?;
        stmt.bind_i64(5, i64::from(local_state))?;
        stmt.bind_i64(6, now)?;
        stmt.execute()
    }

    pub fn set_pdf_asset_local_state(&self, asset_id: &str, local_state: i32) -> Result<bool, String> {
        let now = now_unix_sec();
        let mut stmt = self.db.prepare(
            "UPDATE pdf_assets SET local_state = ?1, last_accessed_at = ?2 WHERE asset_id = ?3",
        )?;
        stmt.bind_i64(1, i64::from(local_state))?;
        stmt.bind_i64(2, now)?;
        stmt.bind_text(3, asset_id)?;
        stmt.execute()?;
        Ok(self.db.changes() > 0)
    }

    pub fn list_pdf_assets(&self) -> Result<Vec<PdfAssetRecord>, String> {
        let mut stmt = self.db.prepare(
            "SELECT asset_id, sha256, byte_size, page_count, local_state, created_at
             FROM pdf_assets WHERE is_deleted = 0 ORDER BY asset_id ASC",
        )?;
        let mut out = Vec::new();
        while stmt.step()? {
            out.push(PdfAssetRecord {
                asset_id: stmt.col_text(0),
                sha256: stmt.col_text(1),
                byte_size: stmt.col_i64(2),
                page_count: stmt.col_i64(3) as i32,
                local_state: stmt.col_i64(4) as i32,
                created_at: stmt.col_i64(5),
            });
        }
        Ok(out)
    }

    // ---- Scratch Sheet Mirroring ----

    pub fn upsert_scratch_sheet(
        &self,
        notebook_id: &str,
        width_pt: f32,
        height_pt: f32,
        strokes_blob: &[u8],
    ) -> Result<(), String> {
        let now_sec = now_unix_sec();
        let now_ms = now_unix_ms() as i64;
        let hash = sha256_hex(strokes_blob);
        self.db.exec("BEGIN IMMEDIATE")?;
        let res = (|| -> Result<(), String> {
            let existing = {
                let mut q = self.db.prepare(
                    "SELECT strokes_hash, width_pt, height_pt, is_deleted FROM scratch_sheets WHERE notebook_id = ?1",
                )?;
                q.bind_text(1, notebook_id)?;
                if q.step()? {
                    Some((
                        q.col_text(0),
                        q.col_f64(1) as f32,
                        q.col_f64(2) as f32,
                        q.col_i64(3) != 0,
                    ))
                } else {
                    None
                }
            };

            let unchanged = matches!(
                existing,
                Some((ref old_hash, old_w, old_h, false))
                    if old_hash == &hash
                        && (old_w - width_pt).abs() < 0.01
                        && (old_h - height_pt).abs() < 0.01
            );

            if !unchanged {
                let mut stmt = self.db.prepare(
                    "INSERT INTO scratch_sheets (notebook_id, width_pt, height_pt, strokes_blob, strokes_hash, updated_at, updated_at_ms, is_deleted, deleted_at, sync_dirty, local_revision)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 0, NULL, 1, 1)
                     ON CONFLICT(notebook_id) DO UPDATE SET
                        width_pt = excluded.width_pt,
                        height_pt = excluded.height_pt,
                        strokes_blob = excluded.strokes_blob,
                        strokes_hash = excluded.strokes_hash,
                        updated_at = excluded.updated_at,
                        updated_at_ms = excluded.updated_at_ms,
                        is_deleted = 0,
                        deleted_at = NULL,
                        sync_dirty = 1,
                        local_revision = scratch_sheets.local_revision + 1",
                )?;
                stmt.bind_text(1, notebook_id)?;
                stmt.bind_f64(2, f64::from(width_pt))?;
                stmt.bind_f64(3, f64::from(height_pt))?;
                stmt.bind_blob(4, strokes_blob)?;
                stmt.bind_text(5, &hash)?;
                stmt.bind_i64(6, now_sec)?;
                stmt.bind_i64(7, now_ms)?;
                stmt.execute()?;
            }

            if !strokes_blob.is_empty() {
                let mut nb = self.db.prepare(
                    "UPDATE notebooks
                     SET is_auto_blank = 0,
                         sync_dirty = 1,
                         local_revision = local_revision + 1
                     WHERE id = ?1 AND is_auto_blank = 1",
                )?;
                nb.bind_text(1, notebook_id)?;
                nb.execute()?;
            }
            Ok(())
        })();
        match res {
            Ok(()) => self.db.exec("COMMIT"),
            Err(e) => {
                let _ = self.db.exec("ROLLBACK");
                Err(e)
            }
        }
    }

    pub fn get_scratch_sheet_blob(&self, notebook_id: &str) -> Result<Option<Vec<u8>>, String> {
        let mut stmt = self.db.prepare(
            "SELECT strokes_blob FROM scratch_sheets WHERE notebook_id = ?1 AND is_deleted = 0",
        )?;
        stmt.bind_text(1, notebook_id)?;
        if stmt.step()? {
            Ok(Some(stmt.col_blob(0)))
        } else {
            Ok(None)
        }
    }

    // ---- Outbox: Dirty Records & Tombstones ----

    pub fn sync_pending_changes(&self, limit: u32) -> Result<Vec<PendingSyncChange>, String> {
        let cap = limit.max(1) as usize;
        let mut out = Vec::new();

        // 1. Folders
        if out.len() < cap {
            let mut stmt = self.db.prepare(
                "SELECT id, name, created_at, updated_at, updated_at_ms, is_deleted, local_revision, ck_system_fields IS NOT NULL
                 FROM folders
                 WHERE sync_dirty = 1 AND (is_deleted = 0 OR ck_system_fields IS NOT NULL)
                 ORDER BY updated_at_ms ASC LIMIT ?1",
            )?;
            stmt.bind_i64(1, (cap - out.len()) as i64)?;
            while stmt.step()? {
                let id = stmt.col_text(0);
                let is_deleted = stmt.col_i64(5) != 0;
                let has_sf = stmt.col_i64(7) != 0;
                // Skip tombstones that were never pushed to CloudKit.
                if is_deleted && !has_sf {
                    continue;
                }
                let payload = FolderPayload {
                    name: stmt.col_text(1),
                    created_at: stmt.col_i64(2),
                    updated_at: stmt.col_i64(3),
                    updated_at_ms: stmt.col_i64(4),
                };
                out.push(PendingSyncChange {
                    record_type: "Folder".into(),
                    record_id: id,
                    is_deleted,
                    local_revision: stmt.col_i64(6).max(0) as u64,
                    payload_json: serde_json::to_string(&payload).map_err(|e| e.to_string())?,
                    has_blob: false,
                    blob_hash: None,
                    has_system_fields: has_sf,
                });
            }
        }

        // 2. Tags
        if out.len() < cap {
            let mut stmt = self.db.prepare(
                "SELECT id, name, updated_at_ms, is_deleted, local_revision, ck_system_fields IS NOT NULL
                 FROM tags
                 WHERE sync_dirty = 1 AND (is_deleted = 0 OR ck_system_fields IS NOT NULL)
                 ORDER BY updated_at_ms ASC LIMIT ?1",
            )?;
            stmt.bind_i64(1, (cap - out.len()) as i64)?;
            while stmt.step()? {
                let id = stmt.col_text(0);
                let name = stmt.col_text(1);
                let is_deleted = stmt.col_i64(3) != 0;
                let has_sf = stmt.col_i64(5) != 0;
                if is_deleted && !has_sf {
                    continue;
                }
                let payload = TagPayload {
                    normalized_name: name.trim().to_lowercase(),
                    name,
                    updated_at_ms: stmt.col_i64(2),
                };
                out.push(PendingSyncChange {
                    record_type: "Tag".into(),
                    record_id: id,
                    is_deleted,
                    local_revision: stmt.col_i64(4).max(0) as u64,
                    payload_json: serde_json::to_string(&payload).map_err(|e| e.to_string())?,
                    has_blob: false,
                    blob_hash: None,
                    has_system_fields: has_sf,
                });
            }
        }

        // 3. PDFAssets (only referenced assets present locally with local_state == 2, or pushed tombstones)
        if out.len() < cap {
            let mut stmt = self.db.prepare(
                "SELECT asset_id, sha256, byte_size, page_count, created_at, is_deleted, local_revision, ck_system_fields IS NOT NULL
                 FROM pdf_assets
                 WHERE sync_dirty = 1
                   AND (is_deleted = 0 OR ck_system_fields IS NOT NULL)
                   AND (
                       is_deleted = 1
                       OR (
                           local_state = 2
                           AND EXISTS (
                               SELECT 1 FROM pages p
                               WHERE p.pdf_asset_id = pdf_assets.asset_id AND p.is_deleted = 0
                           )
                       )
                   )
                 ORDER BY created_at ASC LIMIT ?1",
            )?;
            stmt.bind_i64(1, (cap - out.len()) as i64)?;
            while stmt.step()? {
                let id = stmt.col_text(0);
                let is_deleted = stmt.col_i64(5) != 0;
                let has_sf = stmt.col_i64(7) != 0;
                if is_deleted && !has_sf {
                    continue;
                }
                let payload = PdfAssetPayload {
                    sha256: stmt.col_text(1),
                    byte_size: stmt.col_i64(2),
                    page_count: stmt.col_i64(3) as i32,
                    created_at: stmt.col_i64(4),
                };
                out.push(PendingSyncChange {
                    record_type: "PDFAsset".into(),
                    record_id: id,
                    is_deleted,
                    local_revision: stmt.col_i64(6).max(0) as u64,
                    payload_json: serde_json::to_string(&payload).map_err(|e| e.to_string())?,
                    has_blob: false,
                    blob_hash: None,
                    has_system_fields: has_sf,
                });
            }
        }

        // 4. Notebooks (skip untouched auto-blank notebooks so fresh installs don't pollute iCloud)
        if out.len() < cap {
            let mut stmt = self.db.prepare(
                "SELECT id, title, folder_id, is_pinned, created_at, updated_at, updated_at_ms, is_deleted, local_revision, ck_system_fields IS NOT NULL
                 FROM notebooks
                 WHERE sync_dirty = 1 AND is_auto_blank = 0 AND (is_deleted = 0 OR ck_system_fields IS NOT NULL)
                 ORDER BY updated_at_ms ASC LIMIT ?1",
            )?;
            stmt.bind_i64(1, (cap - out.len()) as i64)?;
            while stmt.step()? {
                let id = stmt.col_text(0);
                let is_deleted = stmt.col_i64(7) != 0;
                let has_sf = stmt.col_i64(9) != 0;
                if is_deleted && !has_sf {
                    continue;
                }
                let payload = NotebookPayload {
                    title: stmt.col_text(1),
                    folder_id: stmt.col_opt_text(2),
                    is_pinned: stmt.col_i64(3) != 0,
                    created_at: stmt.col_i64(4),
                    updated_at: stmt.col_i64(5),
                    updated_at_ms: stmt.col_i64(6),
                };
                out.push(PendingSyncChange {
                    record_type: "Notebook".into(),
                    record_id: id,
                    is_deleted,
                    local_revision: stmt.col_i64(8).max(0) as u64,
                    payload_json: serde_json::to_string(&payload).map_err(|e| e.to_string())?,
                    has_blob: false,
                    blob_hash: None,
                    has_system_fields: has_sf,
                });
            }
        }

        // 5. NotebookTags
        if out.len() < cap {
            let mut stmt = self.db.prepare(
                "SELECT nt.notebook_id, nt.tag_id, nt.updated_at_ms, nt.is_deleted, nt.local_revision, nt.ck_system_fields IS NOT NULL
                 FROM notebook_tags nt
                 INNER JOIN notebooks n ON n.id = nt.notebook_id
                 WHERE nt.sync_dirty = 1 AND n.is_auto_blank = 0 AND (nt.is_deleted = 0 OR nt.ck_system_fields IS NOT NULL)
                 ORDER BY nt.updated_at_ms ASC LIMIT ?1",
            )?;
            stmt.bind_i64(1, (cap - out.len()) as i64)?;
            while stmt.step()? {
                let nb_id = stmt.col_text(0);
                let tag_id = stmt.col_text(1);
                let is_deleted = stmt.col_i64(3) != 0;
                let has_sf = stmt.col_i64(5) != 0;
                if is_deleted && !has_sf {
                    continue;
                }
                let record_id = make_notebook_tag_record_id(&nb_id, &tag_id);
                let payload = NotebookTagPayload {
                    notebook_id: nb_id,
                    tag_id,
                    updated_at_ms: stmt.col_i64(2),
                };
                out.push(PendingSyncChange {
                    record_type: "NotebookTag".into(),
                    record_id,
                    is_deleted,
                    local_revision: stmt.col_i64(4).max(0) as u64,
                    payload_json: serde_json::to_string(&payload).map_err(|e| e.to_string())?,
                    has_blob: false,
                    blob_hash: None,
                    has_system_fields: has_sf,
                });
            }
        }

        // 6. Pages (skip pages belonging to untouched auto-blank notebooks)
        if out.len() < cap {
            let mut stmt = self.db.prepare(
                "SELECT p.id, p.notebook_id, p.order_rank, p.surface, p.template, p.width_pt, p.height_pt,
                        p.right_margin_pt, p.pdf_asset_id, p.pdf_page_index, p.updated_at, p.updated_at_ms,
                        p.is_deleted, p.local_revision, p.ck_system_fields IS NOT NULL, p.strokes_blob
                 FROM pages p
                 INNER JOIN notebooks n ON n.id = p.notebook_id
                 WHERE p.sync_dirty = 1 AND n.is_auto_blank = 0 AND (p.is_deleted = 0 OR p.ck_system_fields IS NOT NULL)
                 ORDER BY p.updated_at_ms ASC LIMIT ?1",
            )?;
            stmt.bind_i64(1, (cap - out.len()) as i64)?;
            while stmt.step()? {
                let id = stmt.col_text(0);
                let is_deleted = stmt.col_i64(12) != 0;
                let has_sf = stmt.col_i64(14) != 0;
                if is_deleted && !has_sf {
                    continue;
                }
                let blob = stmt.col_blob(15);
                let blob_hash = sha256_hex(&blob);
                let pdf_page_index = if stmt.col_is_null(9) {
                    None
                } else {
                    Some(stmt.col_i64(9) as i32)
                };
                let payload = PagePayload {
                    notebook_id: stmt.col_text(1),
                    order_rank: stmt.col_text(2),
                    surface: stmt.col_i64(3).max(0) as u32,
                    template: stmt.col_i64(4).max(0) as u32,
                    width_pt: stmt.col_f64(5) as f32,
                    height_pt: stmt.col_f64(6) as f32,
                    right_margin_pt: stmt.col_f64(7) as f32,
                    pdf_asset_id: stmt.col_opt_text(8),
                    pdf_page_index,
                    updated_at: stmt.col_i64(10),
                    updated_at_ms: stmt.col_i64(11),
                    strokes_hash: blob_hash.clone(),
                };
                out.push(PendingSyncChange {
                    record_type: "Page".into(),
                    record_id: id,
                    is_deleted,
                    local_revision: stmt.col_i64(13).max(0) as u64,
                    payload_json: serde_json::to_string(&payload).map_err(|e| e.to_string())?,
                    has_blob: !is_deleted,
                    blob_hash: Some(blob_hash),
                    has_system_fields: has_sf,
                });
            }
        }

        // 7. ScratchSheets
        if out.len() < cap {
            let mut stmt = self.db.prepare(
                "SELECT s.notebook_id, s.width_pt, s.height_pt, s.strokes_hash, s.updated_at, s.updated_at_ms,
                        s.is_deleted, s.local_revision, s.ck_system_fields IS NOT NULL
                 FROM scratch_sheets s
                 INNER JOIN notebooks n ON n.id = s.notebook_id
                 WHERE s.sync_dirty = 1 AND n.is_auto_blank = 0 AND (s.is_deleted = 0 OR s.ck_system_fields IS NOT NULL)
                 ORDER BY s.updated_at_ms ASC LIMIT ?1",
            )?;
            stmt.bind_i64(1, (cap - out.len()) as i64)?;
            while stmt.step()? {
                let nb_id = stmt.col_text(0);
                let is_deleted = stmt.col_i64(6) != 0;
                let has_sf = stmt.col_i64(8) != 0;
                if is_deleted && !has_sf {
                    continue;
                }
                let hash = stmt.col_text(3);
                let payload = ScratchSheetPayload {
                    notebook_id: nb_id.clone(),
                    width_pt: stmt.col_f64(1) as f32,
                    height_pt: stmt.col_f64(2) as f32,
                    updated_at: stmt.col_i64(4),
                    updated_at_ms: stmt.col_i64(5),
                    strokes_hash: hash.clone(),
                };
                out.push(PendingSyncChange {
                    record_type: "ScratchSheet".into(),
                    record_id: format!("scr_{nb_id}"),
                    is_deleted,
                    local_revision: stmt.col_i64(7).max(0) as u64,
                    payload_json: serde_json::to_string(&payload).map_err(|e| e.to_string())?,
                    has_blob: !is_deleted,
                    blob_hash: Some(hash),
                    has_system_fields: has_sf,
                });
            }
        }

        Ok(out)
    }

    pub fn sync_read_record_blob(
        &self,
        record_type: &str,
        record_id: &str,
    ) -> Result<Option<Vec<u8>>, String> {
        match record_type {
            "Page" => {
                let mut stmt = self
                    .db
                    .prepare("SELECT strokes_blob FROM pages WHERE id = ?1")?;
                stmt.bind_text(1, record_id)?;
                if stmt.step()? {
                    Ok(Some(stmt.col_blob(0)))
                } else {
                    Ok(None)
                }
            }
            "ScratchSheet" => {
                let nb_id = record_id.strip_prefix("scr_").unwrap_or(record_id);
                let mut stmt = self
                    .db
                    .prepare("SELECT strokes_blob FROM scratch_sheets WHERE notebook_id = ?1")?;
                stmt.bind_text(1, nb_id)?;
                if stmt.step()? {
                    Ok(Some(stmt.col_blob(0)))
                } else {
                    Ok(None)
                }
            }
            _ => Ok(None),
        }
    }

    pub fn sync_read_system_fields(
        &self,
        record_type: &str,
        record_id: &str,
    ) -> Result<Option<Vec<u8>>, String> {
        if record_type == "NotebookTag" {
            let Some((nb_id, tag_id)) = parse_notebook_tag_record_id(record_id) else {
                return Ok(None);
            };
            let mut stmt = self.db.prepare(
                "SELECT ck_system_fields FROM notebook_tags WHERE notebook_id = ?1 AND tag_id = ?2",
            )?;
            stmt.bind_text(1, &nb_id)?;
            stmt.bind_text(2, &tag_id)?;
            if stmt.step()? && !stmt.col_is_null(0) {
                return Ok(Some(stmt.col_blob(0)));
            }
            return Ok(None);
        }

        let (table, pk_col, pk_val) = table_and_pk_for_record(record_type, record_id)?;
        let sql = format!("SELECT ck_system_fields FROM {table} WHERE {pk_col} = ?1");
        let mut stmt = self.db.prepare(&sql)?;
        stmt.bind_text(1, pk_val)?;
        if stmt.step()? && !stmt.col_is_null(0) {
            Ok(Some(stmt.col_blob(0)))
        } else {
            Ok(None)
        }
    }

    /// Marks a record as pushed if its `local_revision` has not advanced while the push was in flight.
    /// If the user edited the record during upload, `sync_dirty` remains `1` so the newer edit pushes next.
    pub fn sync_mark_pushed(
        &self,
        record_type: &str,
        record_id: &str,
        pushed_local_revision: u64,
        pushed_blob_hash: Option<&str>,
        system_fields: Option<&[u8]>,
    ) -> Result<bool, String> {
        if record_type == "NotebookTag" {
            let Some((nb_id, tag_id)) = parse_notebook_tag_record_id(record_id) else {
                return Err("invalid NotebookTag record_id".into());
            };
            let mut stmt = self.db.prepare(
                "UPDATE notebook_tags
                 SET ck_system_fields = ?1,
                     sync_dirty = CASE WHEN local_revision = ?2 THEN 0 ELSE 1 END
                 WHERE notebook_id = ?3 AND tag_id = ?4",
            )?;
            match system_fields {
                Some(sf) if !sf.is_empty() => stmt.bind_blob(1, sf)?,
                _ => stmt.bind_null(1)?,
            }
            stmt.bind_i64(2, pushed_local_revision as i64)?;
            stmt.bind_text(3, &nb_id)?;
            stmt.bind_text(4, &tag_id)?;
            stmt.execute()?;
            return Ok(self.db.changes() > 0);
        }

        let (table, pk_col, pk_val) = table_and_pk_for_record(record_type, record_id)?;
        let has_base_hash = matches!(record_type, "Page" | "ScratchSheet");
        if has_base_hash {
            let sql = format!(
                "UPDATE {table}
                 SET ck_system_fields = ?1,
                     sync_base_hash = COALESCE(?2, sync_base_hash),
                     sync_dirty = CASE WHEN local_revision = ?3 THEN 0 ELSE 1 END
                 WHERE {pk_col} = ?4"
            );
            let mut stmt = self.db.prepare(&sql)?;
            match system_fields {
                Some(sf) if !sf.is_empty() => stmt.bind_blob(1, sf)?,
                _ => stmt.bind_null(1)?,
            }
            stmt.bind_opt_text(2, pushed_blob_hash)?;
            stmt.bind_i64(3, pushed_local_revision as i64)?;
            stmt.bind_text(4, pk_val)?;
            stmt.execute()?;
        } else {
            let sql = format!(
                "UPDATE {table}
                 SET ck_system_fields = ?1,
                     sync_dirty = CASE WHEN local_revision = ?2 THEN 0 ELSE 1 END
                 WHERE {pk_col} = ?3"
            );
            let mut stmt = self.db.prepare(&sql)?;
            match system_fields {
                Some(sf) if !sf.is_empty() => stmt.bind_blob(1, sf)?,
                _ => stmt.bind_null(1)?,
            }
            stmt.bind_i64(2, pushed_local_revision as i64)?;
            stmt.bind_text(3, pk_val)?;
            stmt.execute()?;
        }
        Ok(self.db.changes() > 0)
    }

    pub fn sync_reset_cloud_metadata(&self, mark_all_dirty: bool) -> Result<(), String> {
        let dirty_val = i64::from(mark_all_dirty);
        self.db.exec("BEGIN IMMEDIATE")?;
        let res = (|| -> Result<(), String> {
            // Preserve `icloud_account_fingerprint_v1` so zone deletion never strips library ownership.
            self.db.exec(
                "DELETE FROM sync_state WHERE key != 'icloud_account_fingerprint_v1'; DELETE FROM sync_deferred;",
            )?;
            for table in ["folders", "tags", "pdf_assets", "notebooks", "notebook_tags"] {
                let sql = format!(
                    "UPDATE {table} SET ck_system_fields = NULL, sync_dirty = CASE WHEN is_deleted = 0 THEN {dirty_val} ELSE 0 END;"
                );
                self.db.exec(&sql)?;
            }
            for table in ["pages", "scratch_sheets"] {
                let sql = format!(
                    "UPDATE {table} SET ck_system_fields = NULL, sync_base_hash = NULL, sync_dirty = CASE WHEN is_deleted = 0 THEN {dirty_val} ELSE 0 END;"
                );
                self.db.exec(&sql)?;
            }
            Ok(())
        })();
        match res {
            Ok(()) => self.db.exec("COMMIT"),
            Err(e) => {
                let _ = self.db.exec("ROLLBACK");
                Err(e)
            }
        }
    }

    // ---- Atomic Remote Batch Apply & Conflict Resolution ----

    pub fn sync_apply_remote_batch(
        &self,
        changes: &[RemoteSyncChange],
        blobs: &[&[u8]],
    ) -> Result<SyncApplySummary, String> {
        let mut ordered: Vec<&RemoteSyncChange> = changes.iter().collect();
        ordered.sort_by_key(|c| (c.is_deleted, record_type_priority(&c.record_type)));

        let mut affected_notebooks = BTreeSet::<String>::new();
        let mut affected_pages = BTreeSet::<String>::new();
        let mut affected_scratch = BTreeSet::<String>::new();
        let mut conflict_copies = Vec::<String>::new();
        let mut saw_remote_active_notebook = false;
        let mut library_changed = false;

        self.db.exec("BEGIN IMMEDIATE")?;
        let res = (|| -> Result<(), String> {
            for change in ordered {
                let blob: &[u8] = match change.blob_index {
                    Some(idx) => blobs.get(idx).copied().ok_or_else(|| {
                        format!(
                            "blob_index {idx} out of bounds for {} {} (blobs.len() = {})",
                            change.record_type,
                            change.record_id,
                            blobs.len()
                        )
                    })?,
                    None => &[],
                };
                let sys_fields: Option<&[u8]> = match change.system_fields_index {
                    Some(idx) => Some(blobs.get(idx).copied().ok_or_else(|| {
                        format!(
                            "system_fields_index {idx} out of bounds for {} {} (blobs.len() = {})",
                            change.record_type,
                            change.record_id,
                            blobs.len()
                        )
                    })?),
                    None => None,
                };

                if change.is_deleted {
                    if self.apply_remote_delete(
                        &change.record_type,
                        &change.record_id,
                        &mut affected_notebooks,
                        &mut affected_pages,
                        &mut affected_scratch,
                    )? {
                        library_changed = true;
                    }
                    continue;
                }

                match change.record_type.as_str() {
                    "Folder" => {
                        let p: FolderPayload = serde_json::from_str(&change.payload_json)
                            .map_err(|e| format!("invalid Folder payload: {e}"))?;
                        self.apply_remote_folder(&change.record_id, &p, sys_fields)?;
                        library_changed = true;
                    }
                    "Tag" => {
                        let p: TagPayload = serde_json::from_str(&change.payload_json)
                            .map_err(|e| format!("invalid Tag payload: {e}"))?;
                        self.apply_remote_tag(&change.record_id, &p, sys_fields)?;
                        library_changed = true;
                    }
                    "PDFAsset" => {
                        let p: PdfAssetPayload = serde_json::from_str(&change.payload_json)
                            .map_err(|e| format!("invalid PDFAsset payload: {e}"))?;
                        self.apply_remote_pdf_asset(&change.record_id, &p, sys_fields)?;
                    }
                    "Notebook" => {
                        let p: NotebookPayload = serde_json::from_str(&change.payload_json)
                            .map_err(|e| format!("invalid Notebook payload: {e}"))?;
                        self.apply_remote_notebook(&change.record_id, &p, sys_fields)?;
                        affected_notebooks.insert(change.record_id.clone());
                        saw_remote_active_notebook = true;
                        library_changed = true;
                    }
                    "NotebookTag" => {
                        let p: NotebookTagPayload = serde_json::from_str(&change.payload_json)
                            .map_err(|e| format!("invalid NotebookTag payload: {e}"))?;
                        if self.apply_remote_notebook_tag(&change.record_id, &p, sys_fields)? {
                            affected_notebooks.insert(p.notebook_id);
                            library_changed = true;
                        }
                    }
                    "Page" => {
                        let p: PagePayload = serde_json::from_str(&change.payload_json)
                            .map_err(|e| format!("invalid Page payload: {e}"))?;
                        let applied = self.apply_remote_page(
                            &change.record_id,
                            &p,
                            blob,
                            sys_fields,
                            false,
                            &mut conflict_copies,
                        )?;
                        if applied {
                            affected_notebooks.insert(p.notebook_id);
                            affected_pages.insert(change.record_id.clone());
                            library_changed = true;
                        }
                    }
                    "ScratchSheet" => {
                        let p: ScratchSheetPayload = serde_json::from_str(&change.payload_json)
                            .map_err(|e| format!("invalid ScratchSheet payload: {e}"))?;
                        if self.apply_remote_scratch_sheet(
                            &change.record_id,
                            &p,
                            blob,
                            sys_fields,
                            false,
                        )? {
                            affected_scratch.insert(p.notebook_id);
                        }
                    }
                    _ => {}
                }
            }

            // Replay any previously deferred out-of-order children whose parents have now arrived.
            self.replay_deferred_records(
                &mut affected_notebooks,
                &mut affected_pages,
                &mut affected_scratch,
                &mut conflict_copies,
                &mut library_changed,
            )?;

            Ok(())
        })();

        if let Err(e) = res {
            let _ = self.db.exec("ROLLBACK");
            return Err(e);
        }

        // Replace untouched cold-launch auto-blank note if remote notebooks exist.
        let replaced_auto_blank = if saw_remote_active_notebook {
            self.remove_untouched_auto_blank_notebook()?
        } else {
            None
        };
        if let Some(ref removed_id) = replaced_auto_blank {
            affected_notebooks.insert(removed_id.clone());
            library_changed = true;
        }

        if let Err(e) = self.db.exec("COMMIT") {
            let _ = self.db.exec("ROLLBACK");
            return Err(e);
        }

        let deferred_count = self.count_deferred_records()?;
        Ok(SyncApplySummary {
            affected_notebook_ids: affected_notebooks.into_iter().collect(),
            affected_page_ids: affected_pages.into_iter().collect(),
            affected_scratch_notebook_ids: affected_scratch.into_iter().collect(),
            conflict_copy_page_ids: conflict_copies,
            replaced_auto_blank_notebook_id: replaced_auto_blank,
            deferred_count,
            library_changed,
        })
    }

    fn record_exists(&self, table: &str, pk_col: &str, pk_val: &str) -> Result<bool, String> {
        let sql = format!("SELECT 1 FROM {table} WHERE {pk_col} = ?1 LIMIT 1");
        let mut stmt = self.db.prepare(&sql)?;
        stmt.bind_text(1, pk_val)?;
        stmt.step()
    }

    fn clear_deferred(&self, record_type: &str, record_id: &str) -> Result<(), String> {
        let mut del = self
            .db
            .prepare("DELETE FROM sync_deferred WHERE record_type = ?1 AND record_id = ?2")?;
        del.bind_text(1, record_type)?;
        del.bind_text(2, record_id)?;
        del.execute()
    }

    fn has_newer_deferred(
        &self,
        record_type: &str,
        record_id: &str,
        incoming_ms: i64,
    ) -> Result<bool, String> {
        let mut q = self.db.prepare(
            "SELECT payload_json FROM sync_deferred WHERE record_type = ?1 AND record_id = ?2",
        )?;
        q.bind_text(1, record_type)?;
        q.bind_text(2, record_id)?;
        if q.step()? {
            let existing_json = q.col_text(0);
            if let Some(existing_ms) = Self::extract_payload_updated_at_ms(&existing_json)
                && existing_ms > incoming_ms
            {
                return Ok(true);
            }
        }
        Ok(false)
    }

    fn extract_payload_updated_at_ms(payload_json: &str) -> Option<i64> {
        let v: serde_json::Value = serde_json::from_str(payload_json).ok()?;
        let ms = v.get("updated_at_ms").and_then(|x| x.as_i64()).unwrap_or(0);
        if ms > 0 {
            Some(ms)
        } else {
            v.get("updated_at").and_then(|x| x.as_i64()).map(|s| s * 1000)
        }
    }

    fn park_deferred(
        &self,
        record_type: &str,
        record_id: &str,
        payload_json: &str,
        blob: Option<&[u8]>,
        sys_fields: Option<&[u8]>,
    ) -> Result<(), String> {
        // Never allow an older deferred payload to downgrade a newer already-deferred payload.
        if let Some(incoming_ms) = Self::extract_payload_updated_at_ms(payload_json) {
            let mut q = self.db.prepare(
                "SELECT payload_json FROM sync_deferred WHERE record_type = ?1 AND record_id = ?2",
            )?;
            q.bind_text(1, record_type)?;
            q.bind_text(2, record_id)?;
            if q.step()? {
                let existing_json = q.col_text(0);
                if let Some(existing_ms) = Self::extract_payload_updated_at_ms(&existing_json)
                    && existing_ms > incoming_ms
                {
                    return Ok(());
                }
            }
        }
        let mut stmt = self.db.prepare(
            "INSERT INTO sync_deferred (record_type, record_id, payload_json, blob_data, ck_system_fields, received_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(record_type, record_id) DO UPDATE SET
                payload_json = excluded.payload_json,
                blob_data = excluded.blob_data,
                ck_system_fields = excluded.ck_system_fields,
                received_at = excluded.received_at",
        )?;
        stmt.bind_text(1, record_type)?;
        stmt.bind_text(2, record_id)?;
        stmt.bind_text(3, payload_json)?;
        match blob {
            Some(b) => stmt.bind_blob(4, b)?,
            None => stmt.bind_null(4)?,
        }
        stmt.bind_blob(5, sys_fields.unwrap_or(&[]))?;
        stmt.bind_i64(6, now_unix_sec())?;
        stmt.execute()
    }

    fn count_deferred_records(&self) -> Result<u32, String> {
        let mut stmt = self.db.prepare("SELECT COUNT(*) FROM sync_deferred")?;
        if stmt.step()? {
            Ok(stmt.col_i64(0).max(0) as u32)
        } else {
            Ok(0)
        }
    }

    fn apply_remote_delete(
        &self,
        record_type: &str,
        record_id: &str,
        affected_notebooks: &mut BTreeSet<String>,
        affected_pages: &mut BTreeSet<String>,
        affected_scratch: &mut BTreeSet<String>,
    ) -> Result<bool, String> {
        let now_ms = now_unix_ms() as i64;
        // Remove any stale deferred entry for this record.
        {
            let mut d = self
                .db
                .prepare("DELETE FROM sync_deferred WHERE record_type = ?1 AND record_id = ?2")?;
            d.bind_text(1, record_type)?;
            d.bind_text(2, record_id)?;
            d.execute()?;
        }

        if record_type == "NotebookTag" {
            let Some((nb_id, tag_id)) = parse_notebook_tag_record_id(record_id) else {
                return Ok(false);
            };
            let mut stmt = self.db.prepare(
                "SELECT sync_dirty, is_deleted FROM notebook_tags WHERE notebook_id = ?1 AND tag_id = ?2",
            )?;
            stmt.bind_text(1, &nb_id)?;
            stmt.bind_text(2, &tag_id)?;
            if !stmt.step()? {
                return Ok(false);
            }
            let dirty = stmt.col_i64(0) != 0;
            let deleted = stmt.col_i64(1) != 0;
            drop(stmt);
            if dirty && !deleted {
                // Edit wins over delete: clear system fields so next push recreates it.
                let mut upd = self.db.prepare(
                    "UPDATE notebook_tags SET ck_system_fields = NULL, sync_dirty = 1 WHERE notebook_id = ?1 AND tag_id = ?2",
                )?;
                upd.bind_text(1, &nb_id)?;
                upd.bind_text(2, &tag_id)?;
                upd.execute()?;
                return Ok(false);
            }
            let mut upd = self.db.prepare(
                "UPDATE notebook_tags SET is_deleted = 1, deleted_at = ?1, sync_dirty = 0, ck_system_fields = NULL WHERE notebook_id = ?2 AND tag_id = ?3",
            )?;
            upd.bind_i64(1, now_ms)?;
            upd.bind_text(2, &nb_id)?;
            upd.bind_text(3, &tag_id)?;
            upd.execute()?;
            affected_notebooks.insert(nb_id);
            return Ok(true);
        }

        let (table, pk_col, pk_val) = table_and_pk_for_record(record_type, record_id)?;
        let query = format!("SELECT sync_dirty, is_deleted FROM {table} WHERE {pk_col} = ?1");
        let mut stmt = self.db.prepare(&query)?;
        stmt.bind_text(1, pk_val)?;
        if !stmt.step()? {
            return Ok(false);
        }
        let dirty = stmt.col_i64(0) != 0;
        let already_deleted = stmt.col_i64(1) != 0;
        drop(stmt);

        let has_dirty_notebook_children = if record_type == "Notebook" && !already_deleted {
            let mut q = self.db.prepare(
                "SELECT 1 FROM pages WHERE notebook_id = ?1 AND is_deleted = 0 AND sync_dirty = 1
                 UNION ALL
                 SELECT 1 FROM scratch_sheets WHERE notebook_id = ?1 AND is_deleted = 0 AND sync_dirty = 1
                 LIMIT 1",
            )?;
            q.bind_text(1, pk_val)?;
            q.step()?
        } else {
            false
        };

        if (dirty || has_dirty_notebook_children) && !already_deleted {
            // Edit wins over delete so unsynced local writing (including child pages or scratch ink)
            // is never silently discarded or stranded under a deleted notebook.
            let resurrect_sql = format!(
                "UPDATE {table} SET ck_system_fields = NULL, sync_dirty = 1, local_revision = local_revision + 1 WHERE {pk_col} = ?1"
            );
            let mut upd = self.db.prepare(&resurrect_sql)?;
            upd.bind_text(1, pk_val)?;
            upd.execute()?;
            if record_type == "Notebook" {
                let mut res_pages = self.db.prepare(
                    "UPDATE pages SET ck_system_fields = NULL, sync_dirty = 1 WHERE notebook_id = ?1 AND is_deleted = 0",
                )?;
                res_pages.bind_text(1, pk_val)?;
                res_pages.execute()?;
                let mut res_scratch = self.db.prepare(
                    "UPDATE scratch_sheets SET ck_system_fields = NULL, sync_dirty = 1 WHERE notebook_id = ?1 AND is_deleted = 0",
                )?;
                res_scratch.bind_text(1, pk_val)?;
                res_scratch.execute()?;
            }
            return Ok(false);
        }

        let delete_sql = format!(
            "UPDATE {table} SET is_deleted = 1, deleted_at = ?1, sync_dirty = 0, ck_system_fields = NULL WHERE {pk_col} = ?2"
        );
        let mut upd = self.db.prepare(&delete_sql)?;
        upd.bind_i64(1, now_ms)?;
        upd.bind_text(2, pk_val)?;
        upd.execute()?;

        match record_type {
            "Folder" => {
                let mut unfile = self
                    .db
                    .prepare("UPDATE notebooks SET folder_id = NULL WHERE folder_id = ?1")?;
                unfile.bind_text(1, pk_val)?;
                unfile.execute()?;
            }
            "Notebook" => {
                affected_notebooks.insert(pk_val.to_string());
                let mut dp = self.db.prepare(
                    "UPDATE pages SET is_deleted = 1, deleted_at = ?1, sync_dirty = 0 WHERE notebook_id = ?2 AND sync_dirty = 0",
                )?;
                dp.bind_i64(1, now_ms)?;
                dp.bind_text(2, pk_val)?;
                dp.execute()?;
                let mut ds = self.db.prepare(
                    "UPDATE scratch_sheets SET is_deleted = 1, deleted_at = ?1, sync_dirty = 0, ck_system_fields = NULL WHERE notebook_id = ?2 AND sync_dirty = 0",
                )?;
                ds.bind_i64(1, now_ms)?;
                ds.bind_text(2, pk_val)?;
                ds.execute()?;
                if self.db.changes() > 0 {
                    affected_scratch.insert(pk_val.to_string());
                }
            }
            "Page" => {
                affected_pages.insert(pk_val.to_string());
                let mut q = self
                    .db
                    .prepare("SELECT notebook_id FROM pages WHERE id = ?1")?;
                q.bind_text(1, pk_val)?;
                if q.step()? {
                    affected_notebooks.insert(q.col_text(0));
                }
            }
            "ScratchSheet" => {
                affected_scratch.insert(pk_val.to_string());
            }
            _ => {}
        }
        Ok(true)
    }

    fn apply_remote_folder(
        &self,
        id: &str,
        p: &FolderPayload,
        sys_fields: Option<&[u8]>,
    ) -> Result<(), String> {
        let remote_ms = if p.updated_at_ms > 0 {
            p.updated_at_ms
        } else {
            p.updated_at * 1000
        };
        let existing = {
            let mut stmt = self
                .db
                .prepare("SELECT sync_dirty, updated_at_ms, is_deleted FROM folders WHERE id = ?1")?;
            stmt.bind_text(1, id)?;
            if stmt.step()? {
                Some((stmt.col_i64(0) != 0, stmt.col_i64(1), stmt.col_i64(2) != 0))
            } else {
                None
            }
        };

        if let Some((dirty, local_ms, is_deleted)) = existing {
            if dirty && !is_deleted && local_ms > remote_ms {
                // Local edit is newer: adopt server system_fields so next push succeeds cleanly.
                let mut upd = self
                    .db
                    .prepare("UPDATE folders SET ck_system_fields = ?1, sync_dirty = 1 WHERE id = ?2")?;
                match sys_fields {
                    Some(sf) => upd.bind_blob(1, sf)?,
                    None => upd.bind_null(1)?,
                }
                upd.bind_text(2, id)?;
                upd.execute()?;
                return Ok(());
            }
            let mut upd = self.db.prepare(
                "UPDATE folders
                 SET name = ?1, created_at = ?2, updated_at = ?3, updated_at_ms = ?4,
                     is_deleted = 0, deleted_at = NULL, sync_dirty = 0, ck_system_fields = ?5
                 WHERE id = ?6",
            )?;
            upd.bind_text(1, &p.name)?;
            upd.bind_i64(2, p.created_at)?;
            upd.bind_i64(3, p.updated_at)?;
            upd.bind_i64(4, remote_ms)?;
            match sys_fields {
                Some(sf) => upd.bind_blob(5, sf)?,
                None => upd.bind_null(5)?,
            }
            upd.bind_text(6, id)?;
            upd.execute()?;
        } else {
            let mut ins = self.db.prepare(
                "INSERT INTO folders (id, name, created_at, updated_at, updated_at_ms, is_deleted, deleted_at, sync_dirty, local_revision, ck_system_fields)
                 VALUES (?1, ?2, ?3, ?4, ?5, 0, NULL, 0, 1, ?6)",
            )?;
            ins.bind_text(1, id)?;
            ins.bind_text(2, &p.name)?;
            ins.bind_i64(3, p.created_at)?;
            ins.bind_i64(4, p.updated_at)?;
            ins.bind_i64(5, remote_ms)?;
            match sys_fields {
                Some(sf) => ins.bind_blob(6, sf)?,
                None => ins.bind_null(6)?,
            }
            ins.execute()?;
        }
        Ok(())
    }

    fn apply_remote_tag(
        &self,
        id: &str,
        p: &TagPayload,
        sys_fields: Option<&[u8]>,
    ) -> Result<(), String> {
        let clean = p.name.trim().trim_start_matches('#');
        if clean.is_empty() {
            return Ok(());
        }
        let remote_ms = p.updated_at_ms.max(1);

        // Check for a case-insensitive name collision with a different active tag ID.
        let collision_id = {
            let mut q = self.db.prepare(
                "SELECT id FROM tags WHERE LOWER(name) = LOWER(?1) AND is_deleted = 0 AND id != ?2 LIMIT 1",
            )?;
            q.bind_text(1, clean)?;
            q.bind_text(2, id)?;
            if q.step()? {
                Some(q.col_text(0))
            } else {
                None
            }
        };

        if let Some(other_id) = collision_id {
            // Deterministic canonicalization: lexicographically smaller tag_id wins.
            if id < other_id.as_str() {
                // Incoming remote tag wins: tombstone local `other_id` and migrate its links to `id`.
                let now_ms = now_unix_ms() as i64;
                let mut tmb = self.db.prepare(
                    "UPDATE tags SET is_deleted = 1, deleted_at = ?1, sync_dirty = 1, local_revision = local_revision + 1 WHERE id = ?2",
                )?;
                tmb.bind_i64(1, now_ms)?;
                tmb.bind_text(2, &other_id)?;
                tmb.execute()?;

                self.upsert_tag_row(id, clean, remote_ms, sys_fields)?;
                self.migrate_notebook_tags(&other_id, id, now_ms)?;
            } else {
                // Existing local `other_id` wins: insert incoming `id` as a dirty tombstone so CloudKit deletes duplicate.
                let now_ms = now_unix_ms() as i64;
                let mut stmt = self.db.prepare(
                    "INSERT INTO tags (id, name, updated_at_ms, is_deleted, deleted_at, sync_dirty, local_revision, ck_system_fields)
                     VALUES (?1, ?2, ?3, 1, ?4, 1, 1, ?5)
                     ON CONFLICT(id) DO UPDATE SET
                        is_deleted = 1, deleted_at = excluded.deleted_at, sync_dirty = 1,
                        local_revision = tags.local_revision + 1, ck_system_fields = excluded.ck_system_fields",
                )?;
                stmt.bind_text(1, id)?;
                stmt.bind_text(2, clean)?;
                stmt.bind_i64(3, remote_ms)?;
                stmt.bind_i64(4, now_ms)?;
                match sys_fields {
                    Some(sf) => stmt.bind_blob(5, sf)?,
                    None => stmt.bind_null(5)?,
                }
                stmt.execute()?;
            }
            return Ok(());
        }

        self.upsert_tag_row(id, clean, remote_ms, sys_fields)
    }

    fn upsert_tag_row(
        &self,
        id: &str,
        name: &str,
        remote_ms: i64,
        sys_fields: Option<&[u8]>,
    ) -> Result<(), String> {
        let mut stmt = self.db.prepare(
            "INSERT INTO tags (id, name, updated_at_ms, is_deleted, deleted_at, sync_dirty, local_revision, ck_system_fields)
             VALUES (?1, ?2, ?3, 0, NULL, 0, 1, ?4)
             ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                updated_at_ms = MAX(tags.updated_at_ms, excluded.updated_at_ms),
                is_deleted = 0,
                deleted_at = NULL,
                sync_dirty = 0,
                ck_system_fields = excluded.ck_system_fields",
        )?;
        stmt.bind_text(1, id)?;
        stmt.bind_text(2, name)?;
        stmt.bind_i64(3, remote_ms)?;
        match sys_fields {
            Some(sf) => stmt.bind_blob(4, sf)?,
            None => stmt.bind_null(4)?,
        }
        stmt.execute()
    }

    fn migrate_notebook_tags(&self, from_tag_id: &str, to_tag_id: &str, now_ms: i64) -> Result<(), String> {
        let mut q = self.db.prepare(
            "SELECT notebook_id FROM notebook_tags WHERE tag_id = ?1 AND is_deleted = 0",
        )?;
        q.bind_text(1, from_tag_id)?;
        let mut nb_ids = Vec::new();
        while q.step()? {
            nb_ids.push(q.col_text(0));
        }
        drop(q);

        for nb_id in nb_ids {
            let mut ins = self.db.prepare(
                "INSERT INTO notebook_tags (notebook_id, tag_id, updated_at_ms, is_deleted, deleted_at, sync_dirty, local_revision)
                 VALUES (?1, ?2, ?3, 0, NULL, 1, 1)
                 ON CONFLICT(notebook_id, tag_id) DO UPDATE SET
                    is_deleted = 0, deleted_at = NULL, sync_dirty = 1,
                    local_revision = notebook_tags.local_revision + 1, updated_at_ms = excluded.updated_at_ms",
            )?;
            ins.bind_text(1, &nb_id)?;
            ins.bind_text(2, to_tag_id)?;
            ins.bind_i64(3, now_ms)?;
            ins.execute()?;
        }

        let mut del = self.db.prepare(
            "UPDATE notebook_tags SET is_deleted = 1, deleted_at = ?1, sync_dirty = 1, local_revision = local_revision + 1 WHERE tag_id = ?2",
        )?;
        del.bind_i64(1, now_ms)?;
        del.bind_text(2, from_tag_id)?;
        del.execute()
    }

    fn apply_remote_pdf_asset(
        &self,
        asset_id: &str,
        p: &PdfAssetPayload,
        sys_fields: Option<&[u8]>,
    ) -> Result<(), String> {
        let now = now_unix_sec();
        let mut stmt = self.db.prepare(
            "INSERT INTO pdf_assets (asset_id, sha256, byte_size, page_count, local_state, sync_dirty, is_deleted, deleted_at, local_revision, ck_system_fields, created_at, last_accessed_at)
             VALUES (?1, ?2, ?3, ?4, 0, 0, 0, NULL, 1, ?5, ?6, ?7)
             ON CONFLICT(asset_id) DO UPDATE SET
                sha256 = excluded.sha256,
                byte_size = excluded.byte_size,
                page_count = excluded.page_count,
                is_deleted = 0,
                deleted_at = NULL,
                sync_dirty = 0,
                ck_system_fields = excluded.ck_system_fields",
        )?;
        stmt.bind_text(1, asset_id)?;
        stmt.bind_text(2, &p.sha256)?;
        stmt.bind_i64(3, p.byte_size)?;
        stmt.bind_i64(4, i64::from(p.page_count))?;
        match sys_fields {
            Some(sf) => stmt.bind_blob(5, sf)?,
            None => stmt.bind_null(5)?,
        }
        stmt.bind_i64(6, p.created_at)?;
        stmt.bind_i64(7, now)?;
        stmt.execute()
    }

    fn apply_remote_notebook(
        &self,
        id: &str,
        p: &NotebookPayload,
        sys_fields: Option<&[u8]>,
    ) -> Result<(), String> {
        let remote_ms = if p.updated_at_ms > 0 {
            p.updated_at_ms
        } else {
            p.updated_at * 1000
        };

        // If the folder hasn't arrived yet, apply the notebook unfiled now so child pages attach
        // immediately, and record a deferred folder link for when the folder arrives later.
        let resolved_folder = match p.folder_id.as_deref() {
            Some(fid) if self.record_exists("folders", "id", fid)? => {
                self.clear_deferred("NotebookFolderLink", id)?;
                Some(fid)
            }
            Some(fid) => {
                self.park_deferred("NotebookFolderLink", id, fid, None, None)?;
                None
            }
            None => {
                self.clear_deferred("NotebookFolderLink", id)?;
                None
            }
        };

        let existing = {
            let mut stmt = self.db.prepare(
                "SELECT sync_dirty, updated_at_ms, is_deleted FROM notebooks WHERE id = ?1",
            )?;
            stmt.bind_text(1, id)?;
            if stmt.step()? {
                Some((stmt.col_i64(0) != 0, stmt.col_i64(1), stmt.col_i64(2) != 0))
            } else {
                None
            }
        };

        if let Some((dirty, local_ms, is_deleted)) = existing {
            if dirty && !is_deleted && local_ms > remote_ms {
                let mut upd = self.db.prepare(
                    "UPDATE notebooks SET ck_system_fields = ?1, sync_dirty = 1 WHERE id = ?2",
                )?;
                match sys_fields {
                    Some(sf) => upd.bind_blob(1, sf)?,
                    None => upd.bind_null(1)?,
                }
                upd.bind_text(2, id)?;
                upd.execute()?;
                return Ok(());
            }
            let mut upd = self.db.prepare(
                "UPDATE notebooks
                 SET title = ?1, folder_id = ?2, is_pinned = ?3, created_at = ?4, updated_at = ?5,
                     updated_at_ms = ?6, is_deleted = 0, deleted_at = NULL, is_auto_blank = 0,
                     sync_dirty = 0, ck_system_fields = ?7
                 WHERE id = ?8",
            )?;
            upd.bind_text(1, &p.title)?;
            upd.bind_opt_text(2, resolved_folder)?;
            upd.bind_i64(3, i64::from(p.is_pinned))?;
            upd.bind_i64(4, p.created_at)?;
            upd.bind_i64(5, p.updated_at)?;
            upd.bind_i64(6, remote_ms)?;
            match sys_fields {
                Some(sf) => upd.bind_blob(7, sf)?,
                None => upd.bind_null(7)?,
            }
            upd.bind_text(8, id)?;
            upd.execute()?;
        } else {
            let mut ins = self.db.prepare(
                "INSERT INTO notebooks (id, title, folder_id, is_pinned, created_at, updated_at, updated_at_ms, is_deleted, deleted_at, is_auto_blank, sync_dirty, local_revision, ck_system_fields)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 0, NULL, 0, 0, 1, ?8)",
            )?;
            ins.bind_text(1, id)?;
            ins.bind_text(2, &p.title)?;
            ins.bind_opt_text(3, resolved_folder)?;
            ins.bind_i64(4, i64::from(p.is_pinned))?;
            ins.bind_i64(5, p.created_at)?;
            ins.bind_i64(6, p.updated_at)?;
            ins.bind_i64(7, remote_ms)?;
            match sys_fields {
                Some(sf) => ins.bind_blob(8, sf)?,
                None => ins.bind_null(8)?,
            }
            ins.execute()?;
        }
        Ok(())
    }

    fn apply_remote_notebook_tag(
        &self,
        record_id: &str,
        p: &NotebookTagPayload,
        sys_fields: Option<&[u8]>,
    ) -> Result<bool, String> {
        if !self.record_exists("notebooks", "id", &p.notebook_id)?
            || !self.record_exists("tags", "id", &p.tag_id)?
        {
            let payload_json = serde_json::to_string(p).map_err(|e| e.to_string())?;
            self.park_deferred("NotebookTag", record_id, &payload_json, None, sys_fields)?;
            return Ok(false);
        }

        // Supersede any previously deferred entry for this NotebookTag.
        self.clear_deferred("NotebookTag", record_id)?;

        // If `p.tag_id` was tombstoned during canonicalization, redirect to its active canonical tag,
        // create/update the canonical link as dirty (without stamping obsolete system fields onto it),
        // and tombstone the obsolete CloudKit link so CloudKit cleans up the duplicate record.
        let effective_tag_id = {
            let mut q = self
                .db
                .prepare("SELECT is_deleted, name FROM tags WHERE id = ?1")?;
            q.bind_text(1, &p.tag_id)?;
            if q.step()? && q.col_i64(0) != 0 {
                let name = q.col_text(1);
                drop(q);
                let mut active = self.db.prepare(
                    "SELECT id FROM tags WHERE LOWER(name) = LOWER(?1) AND is_deleted = 0 LIMIT 1",
                )?;
                active.bind_text(1, &name)?;
                if active.step()? {
                    active.col_text(0)
                } else {
                    p.tag_id.clone()
                }
            } else {
                p.tag_id.clone()
            }
        };

        if effective_tag_id != p.tag_id {
            let now_ms = now_unix_ms() as i64;
            let mut canonical = self.db.prepare(
                "INSERT INTO notebook_tags (notebook_id, tag_id, updated_at_ms, is_deleted, deleted_at, sync_dirty, local_revision)
                 VALUES (?1, ?2, ?3, 0, NULL, 1, 1)
                 ON CONFLICT(notebook_id, tag_id) DO UPDATE SET
                    is_deleted = 0,
                    deleted_at = NULL,
                    updated_at_ms = MAX(notebook_tags.updated_at_ms, excluded.updated_at_ms),
                    sync_dirty = 1,
                    local_revision = notebook_tags.local_revision + 1",
            )?;
            canonical.bind_text(1, &p.notebook_id)?;
            canonical.bind_text(2, &effective_tag_id)?;
            canonical.bind_i64(3, p.updated_at_ms.max(now_ms))?;
            canonical.execute()?;

            let mut obsolete = self.db.prepare(
                "INSERT INTO notebook_tags (notebook_id, tag_id, updated_at_ms, is_deleted, deleted_at, sync_dirty, local_revision, ck_system_fields)
                 VALUES (?1, ?2, ?3, 1, ?4, 1, 1, ?5)
                 ON CONFLICT(notebook_id, tag_id) DO UPDATE SET
                    is_deleted = 1,
                    deleted_at = excluded.deleted_at,
                    sync_dirty = 1,
                    local_revision = notebook_tags.local_revision + 1,
                    ck_system_fields = COALESCE(excluded.ck_system_fields, notebook_tags.ck_system_fields)",
            )?;
            obsolete.bind_text(1, &p.notebook_id)?;
            obsolete.bind_text(2, &p.tag_id)?;
            obsolete.bind_i64(3, p.updated_at_ms)?;
            obsolete.bind_i64(4, now_ms)?;
            match sys_fields {
                Some(sf) => obsolete.bind_blob(5, sf)?,
                None => obsolete.bind_null(5)?,
            }
            obsolete.execute()?;
            return Ok(true);
        }

        let mut stmt = self.db.prepare(
            "INSERT INTO notebook_tags (notebook_id, tag_id, updated_at_ms, is_deleted, deleted_at, sync_dirty, local_revision, ck_system_fields)
             VALUES (?1, ?2, ?3, 0, NULL, 0, 1, ?4)
             ON CONFLICT(notebook_id, tag_id) DO UPDATE SET
                is_deleted = 0, deleted_at = NULL, updated_at_ms = MAX(notebook_tags.updated_at_ms, excluded.updated_at_ms),
                sync_dirty = 0, ck_system_fields = excluded.ck_system_fields",
        )?;
        stmt.bind_text(1, &p.notebook_id)?;
        stmt.bind_text(2, &effective_tag_id)?;
        stmt.bind_i64(3, p.updated_at_ms)?;
        match sys_fields {
            Some(sf) => stmt.bind_blob(4, sf)?,
            None => stmt.bind_null(4)?,
        }
        stmt.execute()?;
        Ok(true)
    }

    fn apply_remote_page(
        &self,
        id: &str,
        p: &PagePayload,
        remote_blob: &[u8],
        sys_fields: Option<&[u8]>,
        from_deferred: bool,
        conflict_copies: &mut Vec<String>,
    ) -> Result<bool, String> {
        let actual_hash = sha256_hex(remote_blob);
        if p.strokes_hash.is_empty() {
            return Err(format!("Page {id} missing required strokes_hash"));
        }
        if p.strokes_hash != actual_hash {
            return Err(format!(
                "Page {id} strokes_hash mismatch: declared {}, actual {actual_hash}",
                p.strokes_hash
            ));
        }
        if !remote_blob.is_empty() {
            crate::codec::decode_page_strokes(remote_blob)
                .map_err(|e| format!("invalid stroke blob for Page {id}: {e}"))?;
        }

        let remote_ms = if p.updated_at_ms > 0 {
            p.updated_at_ms
        } else {
            p.updated_at * 1000
        };

        if !self.record_exists("notebooks", "id", &p.notebook_id)? {
            let payload_json = serde_json::to_string(p).map_err(|e| e.to_string())?;
            self.park_deferred("Page", id, &payload_json, Some(remote_blob), sys_fields)?;
            return Ok(false);
        }

        // Never allow an older incoming revision to supersede a strictly newer deferred entry;
        // let `replay_deferred_records` apply the newer deferred revision instead.
        if !from_deferred {
            if self.has_newer_deferred("Page", id, remote_ms)? {
                return Ok(false);
            }
            self.clear_deferred("Page", id)?;
        }

        let remote_hash = actual_hash;
        let order_rank = if p.order_rank.is_empty() {
            rank_from_index(0)
        } else {
            p.order_rank.clone()
        };

        // Check if this page already exists locally.
        let local = {
            let mut stmt = self.db.prepare(
                "SELECT sync_dirty, is_deleted, updated_at_ms, strokes_blob, sync_base_hash,
                        order_rank, surface, template, width_pt, height_pt, right_margin_pt,
                        pdf_asset_id, pdf_page_index
                 FROM pages WHERE id = ?1",
            )?;
            stmt.bind_text(1, id)?;
            if stmt.step()? {
                let pdf_idx = if stmt.col_is_null(12) {
                    None
                } else {
                    Some(stmt.col_i64(12) as i32)
                };
                Some((
                    stmt.col_i64(0) != 0,
                    stmt.col_i64(1) != 0,
                    stmt.col_i64(2),
                    stmt.col_blob(3),
                    stmt.col_opt_text(4),
                    stmt.col_text(5),
                    stmt.col_i64(6).max(0) as u32,
                    stmt.col_i64(7).max(0) as u32,
                    stmt.col_f64(8) as f32,
                    stmt.col_f64(9) as f32,
                    stmt.col_f64(10) as f32,
                    stmt.col_opt_text(11),
                    pdf_idx,
                ))
            } else {
                None
            }
        };

        if let Some((
            local_dirty,
            local_deleted,
            local_ms,
            local_blob,
            base_hash,
            local_rank,
            local_surface,
            local_template,
            local_w,
            local_h,
            local_margin,
            local_pdf_id,
            local_pdf_idx,
        )) = local
        {
            // Never let a replayed deferred revision overwrite an already-applied newer revision.
            if from_deferred && local_ms > remote_ms {
                return Ok(false);
            }

            let local_hash = sha256_hex(&local_blob);
            let merged_margin = local_margin.max(p.right_margin_pt);
            let base_matches_local = base_hash.as_deref() == Some(local_hash.as_str());
            let base_matches_remote = base_hash.as_deref() == Some(remote_hash.as_str());

            let is_true_ink_conflict = local_dirty
                && !local_deleted
                && local_hash != remote_hash
                && !base_matches_local
                && !base_matches_remote
                && !local_blob.is_empty()
                && !remote_blob.is_empty();

            if is_true_ink_conflict {
                // Zero-Loss Conflict Copy: preserve local strokes on a new sibling page right after `id`.
                let next_rank = self.next_page_rank_after(&p.notebook_id, &order_rank, id)?;
                let conflict_rank = rank_between(&order_rank, next_rank.as_deref());
                let conflict_id = generate_id("pg");
                let now_sec = now_unix_sec();
                let now_ms = now_unix_ms() as i64;

                let mut ins = self.db.prepare(
                    "INSERT INTO pages (id, notebook_id, page_index, order_rank, surface, template, width_pt, height_pt,
                                        updated_at, updated_at_ms, strokes_blob, pdf_asset_id, pdf_page_index, right_margin_pt,
                                        is_deleted, deleted_at, sync_dirty, local_revision, sync_base_hash, ck_system_fields)
                     VALUES (?1, ?2, 0, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, 0, NULL, 1, 1, NULL, NULL)",
                )?;
                ins.bind_text(1, &conflict_id)?;
                ins.bind_text(2, &p.notebook_id)?;
                ins.bind_text(3, &conflict_rank)?;
                ins.bind_i64(4, i64::from(local_surface))?;
                ins.bind_i64(5, i64::from(local_template))?;
                ins.bind_f64(6, f64::from(local_w))?;
                ins.bind_f64(7, f64::from(local_h))?;
                ins.bind_i64(8, now_sec)?;
                ins.bind_i64(9, now_ms)?;
                ins.bind_blob(10, &local_blob)?;
                ins.bind_opt_text(11, local_pdf_id.as_deref())?;
                match local_pdf_idx {
                    Some(pi) => ins.bind_i64(12, i64::from(pi))?,
                    None => ins.bind_null(12)?,
                }
                ins.bind_f64(13, f64::from(local_margin))?;
                ins.execute()?;
                conflict_copies.push(conflict_id);

                // Apply server state cleanly to original page `id`.
                self.update_page_from_remote(
                    id,
                    p,
                    &order_rank,
                    merged_margin,
                    remote_ms,
                    remote_blob,
                    &remote_hash,
                    sys_fields,
                    false,
                )?;
                return Ok(true);
            }

            // Local edited ink while remote only changed metadata (base == remote): keep local blob, adopt server system_fields.
            if local_dirty && !local_deleted && local_hash != remote_hash && (base_matches_remote || remote_blob.is_empty()) {
                let keep_local_meta = local_ms >= remote_ms;
                let final_surface = if keep_local_meta { local_surface } else { p.surface };
                let final_template = if keep_local_meta { local_template } else { p.template };
                let final_rank = if keep_local_meta && !local_rank.is_empty() {
                    local_rank
                } else {
                    order_rank
                };
                let mut upd = self.db.prepare(
                    "UPDATE pages
                     SET order_rank = ?1, surface = ?2, template = ?3, right_margin_pt = ?4,
                         ck_system_fields = ?5, sync_dirty = 1, local_revision = local_revision + 1
                     WHERE id = ?6",
                )?;
                upd.bind_text(1, &final_rank)?;
                upd.bind_i64(2, i64::from(final_surface))?;
                upd.bind_i64(3, i64::from(final_template))?;
                upd.bind_f64(4, f64::from(merged_margin))?;
                match sys_fields {
                    Some(sf) => upd.bind_blob(5, sf)?,
                    None => upd.bind_null(5)?,
                }
                upd.bind_text(6, id)?;
                upd.execute()?;
                return Ok(true);
            }

            // Metadata-only conflict or clean local page: accept server ink, keep MAX(right_margin_pt).
            let need_repush = local_dirty && !local_deleted && (merged_margin > p.right_margin_pt || local_ms > remote_ms);
            self.update_page_from_remote(
                id,
                p,
                &order_rank,
                merged_margin,
                remote_ms,
                remote_blob,
                &remote_hash,
                sys_fields,
                need_repush,
            )?;
            return Ok(true);
        }

        // Brand-new remote page.
        let mut ins = self.db.prepare(
            "INSERT INTO pages (id, notebook_id, page_index, order_rank, surface, template, width_pt, height_pt,
                                updated_at, updated_at_ms, strokes_blob, pdf_asset_id, pdf_page_index, right_margin_pt,
                                is_deleted, deleted_at, sync_dirty, local_revision, sync_base_hash, ck_system_fields)
             VALUES (?1, ?2, 0, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, 0, NULL, 0, 1, ?14, ?15)",
        )?;
        ins.bind_text(1, id)?;
        ins.bind_text(2, &p.notebook_id)?;
        ins.bind_text(3, &order_rank)?;
        ins.bind_i64(4, i64::from(p.surface))?;
        ins.bind_i64(5, i64::from(p.template))?;
        ins.bind_f64(6, f64::from(p.width_pt))?;
        ins.bind_f64(7, f64::from(p.height_pt))?;
        ins.bind_i64(8, p.updated_at)?;
        ins.bind_i64(9, remote_ms)?;
        ins.bind_blob(10, remote_blob)?;
        ins.bind_opt_text(11, p.pdf_asset_id.as_deref())?;
        match p.pdf_page_index {
            Some(pi) => ins.bind_i64(12, i64::from(pi))?,
            None => ins.bind_null(12)?,
        }
        ins.bind_f64(13, f64::from(p.right_margin_pt))?;
        ins.bind_text(14, &remote_hash)?;
        match sys_fields {
            Some(sf) => ins.bind_blob(15, sf)?,
            None => ins.bind_null(15)?,
        }
        ins.execute()?;
        Ok(true)
    }

    #[allow(clippy::too_many_arguments)]
    fn update_page_from_remote(
        &self,
        id: &str,
        p: &PagePayload,
        order_rank: &str,
        merged_margin: f32,
        remote_ms: i64,
        remote_blob: &[u8],
        remote_hash: &str,
        sys_fields: Option<&[u8]>,
        keep_dirty: bool,
    ) -> Result<(), String> {
        let mut upd = self.db.prepare(
            "UPDATE pages
             SET notebook_id = ?1, order_rank = ?2, surface = ?3, template = ?4, width_pt = ?5, height_pt = ?6,
                 updated_at = ?7, updated_at_ms = ?8, strokes_blob = ?9, pdf_asset_id = ?10, pdf_page_index = ?11,
                 right_margin_pt = ?12, is_deleted = 0, deleted_at = NULL,
                 sync_dirty = ?13, local_revision = local_revision + 1, sync_base_hash = ?14, ck_system_fields = ?15
             WHERE id = ?16",
        )?;
        upd.bind_text(1, &p.notebook_id)?;
        upd.bind_text(2, order_rank)?;
        upd.bind_i64(3, i64::from(p.surface))?;
        upd.bind_i64(4, i64::from(p.template))?;
        upd.bind_f64(5, f64::from(p.width_pt))?;
        upd.bind_f64(6, f64::from(p.height_pt))?;
        upd.bind_i64(7, p.updated_at)?;
        upd.bind_i64(8, remote_ms)?;
        upd.bind_blob(9, remote_blob)?;
        upd.bind_opt_text(10, p.pdf_asset_id.as_deref())?;
        match p.pdf_page_index {
            Some(pi) => upd.bind_i64(11, i64::from(pi))?,
            None => upd.bind_null(11)?,
        }
        upd.bind_f64(12, f64::from(merged_margin))?;
        upd.bind_i64(13, i64::from(keep_dirty))?;
        upd.bind_text(14, remote_hash)?;
        match sys_fields {
            Some(sf) => upd.bind_blob(15, sf)?,
            None => upd.bind_null(15)?,
        }
        upd.bind_text(16, id)?;
        upd.execute()
    }

    fn next_page_rank_after(
        &self,
        notebook_id: &str,
        rank: &str,
        exclude_id: &str,
    ) -> Result<Option<String>, String> {
        let mut stmt = self.db.prepare(
            "SELECT order_rank FROM pages
             WHERE notebook_id = ?1 AND is_deleted = 0 AND id != ?2 AND order_rank > ?3
             ORDER BY order_rank ASC LIMIT 1",
        )?;
        stmt.bind_text(1, notebook_id)?;
        stmt.bind_text(2, exclude_id)?;
        stmt.bind_text(3, rank)?;
        if stmt.step()? {
            Ok(Some(stmt.col_text(0)))
        } else {
            Ok(None)
        }
    }

    fn apply_remote_scratch_sheet(
        &self,
        record_id: &str,
        p: &ScratchSheetPayload,
        remote_blob: &[u8],
        sys_fields: Option<&[u8]>,
        from_deferred: bool,
    ) -> Result<bool, String> {
        let actual_hash = sha256_hex(remote_blob);
        if p.strokes_hash.is_empty() {
            return Err(format!("ScratchSheet {record_id} missing required strokes_hash"));
        }
        if p.strokes_hash != actual_hash {
            return Err(format!(
                "ScratchSheet {record_id} strokes_hash mismatch: declared {}, actual {actual_hash}",
                p.strokes_hash
            ));
        }
        if !remote_blob.is_empty() {
            crate::codec::decode_page_strokes(remote_blob)
                .map_err(|e| format!("invalid stroke blob for ScratchSheet {record_id}: {e}"))?;
        }

        let remote_ms = if p.updated_at_ms > 0 {
            p.updated_at_ms
        } else {
            p.updated_at * 1000
        };

        if !self.record_exists("notebooks", "id", &p.notebook_id)? {
            let payload_json = serde_json::to_string(p).map_err(|e| e.to_string())?;
            self.park_deferred("ScratchSheet", record_id, &payload_json, Some(remote_blob), sys_fields)?;
            return Ok(false);
        }

        if !from_deferred {
            if self.has_newer_deferred("ScratchSheet", record_id, remote_ms)? {
                return Ok(false);
            }
            self.clear_deferred("ScratchSheet", record_id)?;
        }

        let remote_hash = actual_hash;

        // Scratch paper is excluded from document pages/export, so resolve conflicts cleanly by LWW timestamp.
        let existing = {
            let mut stmt = self.db.prepare(
                "SELECT sync_dirty, updated_at_ms, is_deleted FROM scratch_sheets WHERE notebook_id = ?1",
            )?;
            stmt.bind_text(1, &p.notebook_id)?;
            if stmt.step()? {
                Some((stmt.col_i64(0) != 0, stmt.col_i64(1), stmt.col_i64(2) != 0))
            } else {
                None
            }
        };

        if let Some((_, local_ms, _)) = existing
            && from_deferred
            && local_ms > remote_ms
        {
            return Ok(false);
        }

        if let Some((dirty, local_ms, is_deleted)) = existing
            && dirty
            && !is_deleted
            && local_ms > remote_ms
        {
            let mut upd = self.db.prepare(
                "UPDATE scratch_sheets SET ck_system_fields = ?1, sync_dirty = 1 WHERE notebook_id = ?2",
            )?;
            match sys_fields {
                Some(sf) => upd.bind_blob(1, sf)?,
                None => upd.bind_null(1)?,
            }
            upd.bind_text(2, &p.notebook_id)?;
            upd.execute()?;
            return Ok(false);
        }

        let mut stmt = self.db.prepare(
            "INSERT INTO scratch_sheets (notebook_id, width_pt, height_pt, strokes_blob, strokes_hash, updated_at, updated_at_ms, is_deleted, deleted_at, sync_dirty, local_revision, sync_base_hash, ck_system_fields)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 0, NULL, 0, 1, ?8, ?9)
             ON CONFLICT(notebook_id) DO UPDATE SET
                width_pt = excluded.width_pt,
                height_pt = excluded.height_pt,
                strokes_blob = excluded.strokes_blob,
                strokes_hash = excluded.strokes_hash,
                updated_at = excluded.updated_at,
                updated_at_ms = excluded.updated_at_ms,
                is_deleted = 0,
                deleted_at = NULL,
                sync_dirty = 0,
                sync_base_hash = excluded.sync_base_hash,
                ck_system_fields = excluded.ck_system_fields",
        )?;
        stmt.bind_text(1, &p.notebook_id)?;
        stmt.bind_f64(2, f64::from(p.width_pt))?;
        stmt.bind_f64(3, f64::from(p.height_pt))?;
        stmt.bind_blob(4, remote_blob)?;
        stmt.bind_text(5, &remote_hash)?;
        stmt.bind_i64(6, p.updated_at)?;
        stmt.bind_i64(7, remote_ms)?;
        stmt.bind_text(8, &remote_hash)?;
        match sys_fields {
            Some(sf) => stmt.bind_blob(9, sf)?,
            None => stmt.bind_null(9)?,
        }
        stmt.execute()?;
        Ok(true)
    }

    fn replay_deferred_records(
        &self,
        affected_notebooks: &mut BTreeSet<String>,
        affected_pages: &mut BTreeSet<String>,
        affected_scratch: &mut BTreeSet<String>,
        conflict_copies: &mut Vec<String>,
        library_changed: &mut bool,
    ) -> Result<(), String> {
        let mut rows = Vec::new();
        {
            let mut stmt = self.db.prepare(
                "SELECT record_type, record_id, payload_json, blob_data, ck_system_fields
                 FROM sync_deferred ORDER BY received_at ASC",
            )?;
            while stmt.step()? {
                let blob = if stmt.col_is_null(3) {
                    None
                } else {
                    Some(stmt.col_blob(3))
                };
                let sf = stmt.col_blob(4);
                rows.push((
                    stmt.col_text(0),
                    stmt.col_text(1),
                    stmt.col_text(2),
                    blob,
                    sf,
                ));
            }
        }

        for (rtype, rid, payload_json, blob, sf) in rows {
            let sys_opt = if sf.is_empty() { None } else { Some(sf.as_slice()) };
            let resolved = match rtype.as_str() {
                "NotebookFolderLink" => {
                    if self.record_exists("folders", "id", &payload_json)? {
                        let mut upd = self.db.prepare(
                            "UPDATE notebooks SET folder_id = ?1 WHERE id = ?2 AND folder_id IS NULL",
                        )?;
                        upd.bind_text(1, &payload_json)?;
                        upd.bind_text(2, &rid)?;
                        upd.execute()?;
                        if self.db.changes() > 0 {
                            affected_notebooks.insert(rid.clone());
                            *library_changed = true;
                        }
                        true
                    } else {
                        false
                    }
                }
                "NotebookTag" => {
                    if let Ok(p) = serde_json::from_str::<NotebookTagPayload>(&payload_json)
                        && self.record_exists("notebooks", "id", &p.notebook_id)?
                        && self.record_exists("tags", "id", &p.tag_id)?
                    {
                        if self.apply_remote_notebook_tag(&rid, &p, sys_opt)? {
                            affected_notebooks.insert(p.notebook_id);
                            *library_changed = true;
                        }
                        true
                    } else {
                        false
                    }
                }
                "Page" => {
                    if let Ok(p) = serde_json::from_str::<PagePayload>(&payload_json)
                        && self.record_exists("notebooks", "id", &p.notebook_id)?
                    {
                        if self.apply_remote_page(
                            &rid,
                            &p,
                            blob.as_deref().unwrap_or(&[]),
                            sys_opt,
                            true,
                            conflict_copies,
                        )? {
                            affected_notebooks.insert(p.notebook_id);
                            affected_pages.insert(rid.clone());
                            *library_changed = true;
                        }
                        true
                    } else {
                        false
                    }
                }
                "ScratchSheet" => {
                    if let Ok(p) = serde_json::from_str::<ScratchSheetPayload>(&payload_json)
                        && self.record_exists("notebooks", "id", &p.notebook_id)?
                    {
                        if self.apply_remote_scratch_sheet(
                            &rid,
                            &p,
                            blob.as_deref().unwrap_or(&[]),
                            sys_opt,
                            true,
                        )? {
                            affected_scratch.insert(p.notebook_id);
                        }
                        true
                    } else {
                        false
                    }
                }
                _ => true,
            };

            if resolved {
                let mut del = self.db.prepare(
                    "DELETE FROM sync_deferred WHERE record_type = ?1 AND record_id = ?2",
                )?;
                del.bind_text(1, &rtype)?;
                del.bind_text(2, &rid)?;
                del.execute()?;
            }
        }
        Ok(())
    }

    fn remove_untouched_auto_blank_notebook(&self) -> Result<Option<String>, String> {
        let candidate = {
            let mut stmt = self.db.prepare(
                "SELECT n.id FROM notebooks n
                 WHERE n.is_auto_blank = 1 AND n.is_deleted = 0
                   AND NOT EXISTS (
                       SELECT 1 FROM pages p
                       WHERE p.notebook_id = n.id AND p.is_deleted = 0 AND LENGTH(p.strokes_blob) > 0
                   )
                   AND NOT EXISTS (
                       SELECT 1 FROM scratch_sheets s
                       WHERE s.notebook_id = n.id AND s.is_deleted = 0 AND LENGTH(s.strokes_blob) > 0
                   )
                 LIMIT 1",
            )?;
            if stmt.step()? {
                Some(stmt.col_text(0))
            } else {
                None
            }
        };
        let Some(nb_id) = candidate else {
            return Ok(None);
        };

        // Hard-delete untouched local auto-blank note (never pushed to CloudKit).
        let mut del = self.db.prepare("DELETE FROM notebooks WHERE id = ?1")?;
        del.bind_text(1, &nb_id)?;
        del.execute()?;
        Ok(Some(nb_id))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::codec::{StoredStroke, encode_page_strokes};
    use crate::types::{
        NotatorPaperSurface, NotatorPaperTemplate, NotatorToolKind, StrokePoint, StrokeStyle,
    };

    fn make_valid_blob(seed: f32) -> Vec<u8> {
        let stroke = StoredStroke {
            id: seed.to_bits() as u64,
            style: StrokeStyle {
                pen_v2: true,
                density: 0,
                tool: NotatorToolKind::FountainPen,
                width_pt: 2.0,
                color: [0.1, 0.1, 0.1, 1.0],
                pressure_sensitivity: 0.5,
                tilt_sensitivity: 0.2,
            },
            points: vec![
                StrokePoint {
                    x: 10.0 + seed,
                    y: 20.0 + seed,
                    timestamp: 0.0,
                    force: 0.5,
                    altitude: 1.0,
                    azimuth_x: 1.0,
                    azimuth_y: 0.0,
                    roll_angle: 0.0,
                    estimation_id: 0,
                },
                StrokePoint {
                    x: 40.0 + seed,
                    y: 50.0 + seed,
                    timestamp: 0.016,
                    force: 0.6,
                    altitude: 1.0,
                    azimuth_x: 1.0,
                    azimuth_y: 0.0,
                    roll_angle: 0.0,
                    estimation_id: 0,
                },
            ],
        };
        encode_page_strokes(&[stroke])
    }

    #[test]
    fn sha256_matches_nist_vectors() {
        assert_eq!(
            sha256_hex(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        assert_eq!(
            sha256_hex(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    #[test]
    fn lexorank_preserves_strict_order_across_repeated_midpoints() {
        let mut a = rank_from_index(0);
        let b = rank_from_index(1);
        assert!(a < b);
        for _ in 0..200 {
            let mid = rank_between(&a, Some(&b));
            assert!(mid > a && mid < b, "expected {a} < {mid} < {b}");
            a = mid;
        }
        let tail = rank_after(Some(&b));
        assert!(tail > b);
    }

    /// Replicates all dirty changes from `src` into `dst`, mimicking a CloudKit push + pull cycle.
    fn replicate_one_way(src: &Storage, dst: &Storage) -> SyncApplySummary {
        let pending = src.sync_pending_changes(500).unwrap();
        let mut blobs_owned: Vec<Vec<u8>> = Vec::new();
        let mut remote_changes = Vec::new();

        for ch in &pending {
            let blob_idx = if ch.has_blob {
                let b = src
                    .sync_read_record_blob(&ch.record_type, &ch.record_id)
                    .unwrap()
                    .unwrap_or_default();
                let idx = blobs_owned.len();
                blobs_owned.push(b);
                Some(idx)
            } else {
                None
            };
            let sf_idx = {
                let idx = blobs_owned.len();
                blobs_owned.push(format!("sf_{}_{}", ch.record_id, ch.local_revision).into_bytes());
                Some(idx)
            };
            remote_changes.push(RemoteSyncChange {
                record_type: ch.record_type.clone(),
                record_id: ch.record_id.clone(),
                is_deleted: ch.is_deleted,
                payload_json: ch.payload_json.clone(),
                blob_index: blob_idx,
                system_fields_index: sf_idx,
            });
            // Mark pushed on source (simulating successful CloudKit upload).
            let sf_bytes = format!("sf_{}_{}", ch.record_id, ch.local_revision).into_bytes();
            src.sync_mark_pushed(
                &ch.record_type,
                &ch.record_id,
                ch.local_revision,
                ch.blob_hash.as_deref(),
                Some(&sf_bytes),
            )
            .unwrap();
        }

        let blob_slices: Vec<&[u8]> = blobs_owned.iter().map(Vec::as_slice).collect();
        dst.sync_apply_remote_batch(&remote_changes, &blob_slices)
            .unwrap()
    }

    #[test]
    fn two_replica_convergence_conflict_copy_out_of_order_and_tag_canonicalization() {
        let dev_a = Storage::open(":memory:").unwrap();
        let dev_b = Storage::open(":memory:").unwrap();

        // Device B starts with an untouched auto-blank note from cold launch.
        let blank_b = dev_b
            .create_notebook(
                "Untitled Note",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Dotted5mm,
            )
            .unwrap();
        dev_b.set_notebook_auto_blank(&blank_b.id, true).unwrap();
        assert!(dev_b.sync_pending_changes(100).unwrap().is_empty());

        // Device A creates folder, tag, notebook, ink, and scratch paper.
        let fld = dev_a.create_folder("Physics").unwrap();
        let tag_a = dev_a.create_tag("Quantum").unwrap();
        let nb = dev_a
            .create_notebook(
                "Wave Functions",
                Some(&fld.id),
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Grid5mm,
            )
            .unwrap();
        dev_a.add_notebook_tag(&nb.id, &tag_a.id).unwrap();
        let base_blob = make_valid_blob(1.0);
        let scratch_blob = make_valid_blob(2.0);
        let edit_a_blob = make_valid_blob(3.0);
        let edit_b_blob = make_valid_blob(4.0);

        dev_a.save_page_blob(&nb.first_page_id, &base_blob).unwrap();
        dev_a
            .upsert_scratch_sheet(&nb.id, 396.0, 612.0, &scratch_blob)
            .unwrap();

        // Deliver out-of-order (Page + ScratchSheet + Notebook BEFORE Folder) to Device B!
        let summary = replicate_one_way(&dev_a, &dev_b);
        assert_eq!(summary.replaced_auto_blank_notebook_id.as_deref(), Some(blank_b.id.as_str()));
        assert_eq!(summary.deferred_count, 0);

        let nb_b = dev_b.get_notebook(&nb.id).unwrap().expect("notebook synced");
        assert_eq!(nb_b.title, "Wave Functions");
        assert_eq!(nb_b.folder_id.as_deref(), Some(fld.id.as_str()));
        assert_eq!(nb_b.tags.len(), 1);
        assert_eq!(dev_b.load_page_blob(&nb.first_page_id).unwrap(), base_blob);
        assert_eq!(
            dev_b.get_scratch_sheet_blob(&nb.id).unwrap().as_deref(),
            Some(scratch_blob.as_slice())
        );

        // Now both devices edit the SAME page offline -> must trigger Zero-Loss Conflict Copy!
        dev_a.save_page_blob(&nb.first_page_id, &edit_a_blob).unwrap();
        dev_b.save_page_blob(&nb.first_page_id, &edit_b_blob).unwrap();

        let conflict_summary = replicate_one_way(&dev_a, &dev_b);
        assert_eq!(conflict_summary.conflict_copy_page_ids.len(), 1);
        let conflict_page_id = &conflict_summary.conflict_copy_page_ids[0];

        // Device B keeps A's ink on original page and B's ink on the new sibling conflict copy.
        assert_eq!(dev_b.load_page_blob(&nb.first_page_id).unwrap(), edit_a_blob);
        assert_eq!(dev_b.load_page_blob(conflict_page_id).unwrap(), edit_b_blob);

        // Pushing B back to A converges both devices to 2 pages with identical ink!
        let _ = replicate_one_way(&dev_b, &dev_a);
        let pages_a = dev_a.list_pages(&nb.id).unwrap();
        let pages_b = dev_b.list_pages(&nb.id).unwrap();
        assert_eq!(pages_a.len(), 2);
        assert_eq!(pages_b.len(), 2);
        assert_eq!(pages_a[0].id, pages_b[0].id);
        assert_eq!(pages_a[1].id, pages_b[1].id);
        assert_eq!(dev_a.load_page_blob(&pages_a[1].id).unwrap(), edit_b_blob);

        // Offline duplicate tag creation with same name ("calculus") canonicalizes cleanly.
        let t_a = dev_a.create_tag("calculus").unwrap();
        let t_b = dev_b.create_tag("Calculus").unwrap();
        assert_ne!(t_a.id, t_b.id);
        let _ = replicate_one_way(&dev_a, &dev_b);
        let _ = replicate_one_way(&dev_b, &dev_a);
        let tags_a = dev_a.list_tags().unwrap();
        let tags_b = dev_b.list_tags().unwrap();
        assert_eq!(tags_a.len(), tags_b.len());
        assert_eq!(
            tags_a.iter().filter(|t| t.name.eq_ignore_ascii_case("calculus")).count(),
            1
        );
        assert_eq!(
            tags_b.iter().filter(|t| t.name.eq_ignore_ascii_case("calculus")).count(),
            1
        );
    }

    #[test]
    fn out_of_order_page_arriving_before_notebook_replays_when_notebook_arrives() {
        let dev = Storage::open(":memory:").unwrap();

        let deferred_blob = make_valid_blob(9.0);
        let page_payload = serde_json::to_string(&PagePayload {
            notebook_id: "nb_future".into(),
            order_rank: rank_from_index(0),
            surface: 0,
            template: 1,
            width_pt: 612.0,
            height_pt: 792.0,
            right_margin_pt: 0.0,
            pdf_asset_id: None,
            pdf_page_index: None,
            updated_at: 100,
            updated_at_ms: 100_000,
            strokes_hash: sha256_hex(&deferred_blob),
        })
        .unwrap();

        let s1 = dev
            .sync_apply_remote_batch(
                &[RemoteSyncChange {
                    record_type: "Page".into(),
                    record_id: "pg_early".into(),
                    is_deleted: false,
                    payload_json: page_payload,
                    blob_index: Some(0),
                    system_fields_index: Some(1),
                }],
                &[deferred_blob.as_slice(), b"sf_pg"],
            )
            .unwrap();
        assert_eq!(s1.deferred_count, 1);
        assert!(dev.get_page_info("pg_early").unwrap().is_none());

        let nb_payload = serde_json::to_string(&NotebookPayload {
            title: "Arrived Late".into(),
            folder_id: Some("fld_even_later".into()),
            is_pinned: false,
            created_at: 100,
            updated_at: 100,
            updated_at_ms: 100_000,
        })
        .unwrap();
        let s2 = dev
            .sync_apply_remote_batch(
                &[RemoteSyncChange {
                    record_type: "Notebook".into(),
                    record_id: "nb_future".into(),
                    is_deleted: false,
                    payload_json: nb_payload,
                    blob_index: None,
                    system_fields_index: Some(0),
                }],
                &[b"sf_nb"],
            )
            .unwrap();
        // Page replayed immediately; only NotebookFolderLink remains deferred!
        assert_eq!(s2.deferred_count, 1);
        assert_eq!(dev.load_page_blob("pg_early").unwrap(), deferred_blob);
        assert_eq!(dev.get_notebook("nb_future").unwrap().unwrap().folder_id, None);

        // Folder arrives even later -> notebook auto-files into it!
        let fld_payload = serde_json::to_string(&FolderPayload {
            name: "Late Folder".into(),
            created_at: 90,
            updated_at: 90,
            updated_at_ms: 90_000,
        })
        .unwrap();
        let s3 = dev
            .sync_apply_remote_batch(
                &[RemoteSyncChange {
                    record_type: "Folder".into(),
                    record_id: "fld_even_later".into(),
                    is_deleted: false,
                    payload_json: fld_payload,
                    blob_index: None,
                    system_fields_index: Some(0),
                }],
                &[b"sf_fld"],
            )
            .unwrap();
        assert_eq!(s3.deferred_count, 0);
        assert_eq!(
            dev.get_notebook("nb_future").unwrap().unwrap().folder_id.as_deref(),
            Some("fld_even_later")
        );
    }

    #[test]
    fn in_flight_revision_guard_preserves_dirty_flag_and_edit_wins_over_delete() {
        let dev = Storage::open(":memory:").unwrap();
        let nb = dev
            .create_notebook(
                "Guard Test",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        dev.save_page_blob(&nb.first_page_id, b"v1").unwrap();
        let pending = dev.sync_pending_changes(50).unwrap();
        let pg_change = pending.iter().find(|c| c.record_id == nb.first_page_id).unwrap();
        let rev_v1 = pg_change.local_revision;

        // Simulate user drawing v2 while v1 is in flight.
        dev.save_page_blob(&nb.first_page_id, b"v2").unwrap();
        dev.sync_mark_pushed(
            "Page",
            &nb.first_page_id,
            rev_v1,
            pg_change.blob_hash.as_deref(),
            Some(b"sf_v1"),
        )
        .unwrap();

        // Because local_revision advanced, page MUST still be dirty!
        let still_pending = dev.sync_pending_changes(50).unwrap();
        assert!(still_pending.iter().any(|c| c.record_id == nb.first_page_id));

        // Remote delete arriving while page has unsynced local edits: edit wins over delete!
        let _ = dev
            .sync_apply_remote_batch(
                &[RemoteSyncChange {
                    record_type: "Page".into(),
                    record_id: nb.first_page_id.clone(),
                    is_deleted: true,
                    payload_json: String::new(),
                    blob_index: None,
                    system_fields_index: None,
                }],
                &[],
            )
            .unwrap();
        assert!(dev.get_page_info(&nb.first_page_id).unwrap().is_some());
        assert!(dev.sync_read_system_fields("Page", &nb.first_page_id).unwrap().is_none());
    }

    #[test]
    fn deferred_older_page_never_overwrites_newer_revision_in_same_batch() {
        let dev = Storage::open(":memory:").unwrap();
        let older_blob = make_valid_blob(10.0);
        let newer_blob = make_valid_blob(20.0);

        let older_payload = serde_json::to_string(&PagePayload {
            notebook_id: "nb_race".into(),
            order_rank: rank_from_index(0),
            surface: 0,
            template: 0,
            width_pt: 612.0,
            height_pt: 792.0,
            right_margin_pt: 0.0,
            pdf_asset_id: None,
            pdf_page_index: None,
            updated_at: 100,
            updated_at_ms: 100_000,
            strokes_hash: sha256_hex(&older_blob),
        })
        .unwrap();

        // Batch 1: older page revision arrives before notebook -> parked in sync_deferred.
        let s1 = dev
            .sync_apply_remote_batch(
                &[RemoteSyncChange {
                    record_type: "Page".into(),
                    record_id: "pg_race".into(),
                    is_deleted: false,
                    payload_json: older_payload,
                    blob_index: Some(0),
                    system_fields_index: Some(1),
                }],
                &[older_blob.as_slice(), b"sf1"],
            )
            .unwrap();
        assert_eq!(s1.deferred_count, 1);

        // Batch 2: notebook + NEWER page revision arrive together.
        let nb_payload = serde_json::to_string(&NotebookPayload {
            title: "Race NB".into(),
            folder_id: None,
            is_pinned: false,
            created_at: 100,
            updated_at: 200,
            updated_at_ms: 200_000,
        })
        .unwrap();
        let newer_payload = serde_json::to_string(&PagePayload {
            notebook_id: "nb_race".into(),
            order_rank: rank_from_index(0),
            surface: 0,
            template: 0,
            width_pt: 612.0,
            height_pt: 792.0,
            right_margin_pt: 0.0,
            pdf_asset_id: None,
            pdf_page_index: None,
            updated_at: 200,
            updated_at_ms: 200_000,
            strokes_hash: sha256_hex(&newer_blob),
        })
        .unwrap();
        let s2 = dev
            .sync_apply_remote_batch(
                &[
                    RemoteSyncChange {
                        record_type: "Notebook".into(),
                        record_id: "nb_race".into(),
                        is_deleted: false,
                        payload_json: nb_payload,
                        blob_index: None,
                        system_fields_index: Some(0),
                    },
                    RemoteSyncChange {
                        record_type: "Page".into(),
                        record_id: "pg_race".into(),
                        is_deleted: false,
                        payload_json: newer_payload,
                        blob_index: Some(1),
                        system_fields_index: Some(2),
                    },
                ],
                &[b"sf_nb", newer_blob.as_slice(), b"sf2"],
            )
            .unwrap();
        assert_eq!(s2.deferred_count, 0);
        assert_eq!(dev.load_page_blob("pg_race").unwrap(), newer_blob);
        assert_eq!(
            dev.sync_read_system_fields("Page", "pg_race").unwrap().as_deref(),
            Some(b"sf2".as_slice())
        );
    }

    #[test]
    fn remote_page_rejects_hash_mismatch_corrupt_blob_and_oob_index() {
        let dev = Storage::open(":memory:").unwrap();
        let nb = dev
            .create_notebook(
                "Validate",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        let valid_blob = make_valid_blob(5.0);
        dev.save_page_blob(&nb.first_page_id, &valid_blob).unwrap();

        // 1. Declared hash does not match actual empty blob (simulating missing CKAsset) -> rejected.
        let mismatch_payload = serde_json::to_string(&PagePayload {
            notebook_id: nb.id.clone(),
            order_rank: rank_from_index(0),
            surface: 0,
            template: 0,
            width_pt: 612.0,
            height_pt: 792.0,
            right_margin_pt: 0.0,
            pdf_asset_id: None,
            pdf_page_index: None,
            updated_at: 300,
            updated_at_ms: 300_000,
            strokes_hash: sha256_hex(&valid_blob),
        })
        .unwrap();
        let err = dev.sync_apply_remote_batch(
            &[RemoteSyncChange {
                record_type: "Page".into(),
                record_id: nb.first_page_id.clone(),
                is_deleted: false,
                payload_json: mismatch_payload,
                blob_index: None,
                system_fields_index: None,
            }],
            &[],
        );
        assert!(err.is_err());
        assert_eq!(dev.load_page_blob(&nb.first_page_id).unwrap(), valid_blob);

        // 2. Corrupt non-NTR3 blob with matching hash -> rejected by codec validation.
        let corrupt = b"not_valid_ntr3_bytes";
        let corrupt_payload = serde_json::to_string(&PagePayload {
            notebook_id: nb.id.clone(),
            order_rank: rank_from_index(0),
            surface: 0,
            template: 0,
            width_pt: 612.0,
            height_pt: 792.0,
            right_margin_pt: 0.0,
            pdf_asset_id: None,
            pdf_page_index: None,
            updated_at: 301,
            updated_at_ms: 301_000,
            strokes_hash: sha256_hex(corrupt),
        })
        .unwrap();
        let err = dev.sync_apply_remote_batch(
            &[RemoteSyncChange {
                record_type: "Page".into(),
                record_id: nb.first_page_id.clone(),
                is_deleted: false,
                payload_json: corrupt_payload.clone(),
                blob_index: Some(0),
                system_fields_index: None,
            }],
            &[corrupt.as_slice()],
        );
        assert!(err.is_err());

        // 3. Out-of-bounds blob_index -> rejected.
        let oob = dev.sync_apply_remote_batch(
            &[RemoteSyncChange {
                record_type: "Page".into(),
                record_id: nb.first_page_id.clone(),
                is_deleted: false,
                payload_json: corrupt_payload,
                blob_index: Some(99),
                system_fields_index: None,
            }],
            &[],
        );
        assert!(oob.is_err());
    }

    #[test]
    fn scratch_only_writing_clears_auto_blank_and_skips_unchanged_revisions() {
        let dev = Storage::open(":memory:").unwrap();
        let nb = dev
            .create_notebook(
                "Untitled Note",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Dotted5mm,
            )
            .unwrap();
        dev.set_notebook_auto_blank(&nb.id, true).unwrap();

        let scratch_blob = make_valid_blob(7.0);
        dev.upsert_scratch_sheet(&nb.id, 396.0, 612.0, &scratch_blob)
            .unwrap();

        // Writing to scratch paper must clear is_auto_blank so incoming remote notes never delete it.
        let remote_nb = serde_json::to_string(&NotebookPayload {
            title: "From Cloud".into(),
            folder_id: None,
            is_pinned: false,
            created_at: 100,
            updated_at: 100,
            updated_at_ms: 100_000,
        })
        .unwrap();
        let summary = dev
            .sync_apply_remote_batch(
                &[RemoteSyncChange {
                    record_type: "Notebook".into(),
                    record_id: "nb_cloud".into(),
                    is_deleted: false,
                    payload_json: remote_nb,
                    blob_index: None,
                    system_fields_index: None,
                }],
                &[],
            )
            .unwrap();
        assert_eq!(summary.replaced_auto_blank_notebook_id, None);
        assert!(dev.get_notebook(&nb.id).unwrap().is_some());
        assert_eq!(
            dev.get_scratch_sheet_blob(&nb.id).unwrap().as_deref(),
            Some(scratch_blob.as_slice())
        );

        // Re-upserting identical scratch bytes after marking pushed must NOT re-dirty the row.
        let pending = dev.sync_pending_changes(50).unwrap();
        let scr = pending
            .iter()
            .find(|c| c.record_type == "ScratchSheet")
            .unwrap();
        dev.sync_mark_pushed(
            "ScratchSheet",
            &scr.record_id,
            scr.local_revision,
            scr.blob_hash.as_deref(),
            Some(b"sf_scr"),
        )
        .unwrap();
        dev.upsert_scratch_sheet(&nb.id, 396.0, 612.0, &scratch_blob)
            .unwrap();
        let after = dev.sync_pending_changes(50).unwrap();
        assert!(!after.iter().any(|c| c.record_type == "ScratchSheet"));
    }

    #[test]
    fn unsent_tombstones_never_starve_live_outbox_records() {
        let dev = Storage::open(":memory:").unwrap();
        for i in 0..210 {
            let f = dev.create_folder(&format!("Temp {i}")).unwrap();
            dev.delete_folder(&f.id).unwrap();
        }
        let live = dev.create_folder("Live Folder").unwrap();

        let pending = dev.sync_pending_changes(100).unwrap();
        assert_eq!(pending.len(), 1);
        assert_eq!(pending[0].record_id, live.id);
        assert!(!pending[0].is_deleted);
    }

    #[test]
    fn canonicalized_notebook_tag_creates_dirty_canonical_link_and_tombstones_obsolete_link() {
        let dev = Storage::open(":memory:").unwrap();
        let nb = dev
            .create_notebook(
                "Tagged Note",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();

        // Winning canonical tag "tag_aaa" and losing duplicate tag "tag_zzz" with same name.
        let t_win = serde_json::to_string(&TagPayload {
            name: "Physics".into(),
            normalized_name: "physics".into(),
            updated_at_ms: 100,
        })
        .unwrap();
        let t_lose = serde_json::to_string(&TagPayload {
            name: "physics".into(),
            normalized_name: "physics".into(),
            updated_at_ms: 200,
        })
        .unwrap();
        let nt_lose = serde_json::to_string(&NotebookTagPayload {
            notebook_id: nb.id.clone(),
            tag_id: "tag_zzz".into(),
            updated_at_ms: 250,
        })
        .unwrap();
        dev.sync_apply_remote_batch(
            &[
                RemoteSyncChange {
                    record_type: "Tag".into(),
                    record_id: "tag_aaa".into(),
                    is_deleted: false,
                    payload_json: t_win,
                    blob_index: None,
                    system_fields_index: Some(0),
                },
                RemoteSyncChange {
                    record_type: "Tag".into(),
                    record_id: "tag_zzz".into(),
                    is_deleted: false,
                    payload_json: t_lose,
                    blob_index: None,
                    system_fields_index: Some(1),
                },
                RemoteSyncChange {
                    record_type: "NotebookTag".into(),
                    record_id: make_notebook_tag_record_id(&nb.id, "tag_zzz"),
                    is_deleted: false,
                    payload_json: nt_lose,
                    blob_index: None,
                    system_fields_index: Some(2),
                },
            ],
            &[b"sf_aaa", b"sf_zzz", b"sf_nt_zzz"],
        )
        .unwrap();

        let pending = dev.sync_pending_changes(100).unwrap();
        let canonical_id = make_notebook_tag_record_id(&nb.id, "tag_aaa");
        let obsolete_id = make_notebook_tag_record_id(&nb.id, "tag_zzz");
        let canonical_change = pending
            .iter()
            .find(|c| c.record_type == "NotebookTag" && c.record_id == canonical_id)
            .expect("canonical NotebookTag should be queued dirty");
        assert!(!canonical_change.is_deleted);
        assert!(!canonical_change.has_system_fields);

        let obsolete_change = pending
            .iter()
            .find(|c| c.record_type == "NotebookTag" && c.record_id == obsolete_id)
            .expect("obsolete NotebookTag should be tombstoned for CloudKit delete");
        assert!(obsolete_change.is_deleted);
        assert!(obsolete_change.has_system_fields);
    }

    #[test]
    fn unreferenced_pdf_asset_is_excluded_from_upload_outbox() {
        let dev = Storage::open(":memory:").unwrap();
        dev.upsert_pdf_asset("pdf_orphan", "deadbeef", 1024, 2, 2)
            .unwrap();
        let pending = dev.sync_pending_changes(50).unwrap();
        assert!(!pending.iter().any(|c| c.record_id == "pdf_orphan"));
    }

    #[test]
    fn newer_deferred_page_wins_over_older_incoming_page_in_same_batch() {
        let dev = Storage::open(":memory:").unwrap();
        let newer_blob = make_valid_blob(200.0);
        let older_blob = make_valid_blob(100.0);

        let newer_payload = serde_json::to_string(&PagePayload {
            notebook_id: "nb_def2".into(),
            order_rank: rank_from_index(0),
            surface: 0,
            template: 0,
            width_pt: 612.0,
            height_pt: 792.0,
            right_margin_pt: 0.0,
            pdf_asset_id: None,
            pdf_page_index: None,
            updated_at: 200,
            updated_at_ms: 200_000,
            strokes_hash: sha256_hex(&newer_blob),
        })
        .unwrap();
        // Batch 1: park revision 200 before notebook arrives.
        let s1 = dev
            .sync_apply_remote_batch(
                &[RemoteSyncChange {
                    record_type: "Page".into(),
                    record_id: "pg_def2".into(),
                    is_deleted: false,
                    payload_json: newer_payload,
                    blob_index: Some(0),
                    system_fields_index: Some(1),
                }],
                &[newer_blob.as_slice(), b"sf200"],
            )
            .unwrap();
        assert_eq!(s1.deferred_count, 1);

        // Batch 2: deliver parent notebook + OLDER revision 100 together.
        let nb_payload = serde_json::to_string(&NotebookPayload {
            title: "Def2".into(),
            folder_id: None,
            is_pinned: false,
            created_at: 100,
            updated_at: 200,
            updated_at_ms: 200_000,
        })
        .unwrap();
        let older_payload = serde_json::to_string(&PagePayload {
            notebook_id: "nb_def2".into(),
            order_rank: rank_from_index(0),
            surface: 0,
            template: 0,
            width_pt: 612.0,
            height_pt: 792.0,
            right_margin_pt: 0.0,
            pdf_asset_id: None,
            pdf_page_index: None,
            updated_at: 100,
            updated_at_ms: 100_000,
            strokes_hash: sha256_hex(&older_blob),
        })
        .unwrap();
        let s2 = dev
            .sync_apply_remote_batch(
                &[
                    RemoteSyncChange {
                        record_type: "Notebook".into(),
                        record_id: "nb_def2".into(),
                        is_deleted: false,
                        payload_json: nb_payload,
                        blob_index: None,
                        system_fields_index: Some(0),
                    },
                    RemoteSyncChange {
                        record_type: "Page".into(),
                        record_id: "pg_def2".into(),
                        is_deleted: false,
                        payload_json: older_payload,
                        blob_index: Some(1),
                        system_fields_index: Some(2),
                    },
                ],
                &[b"sf_nb", older_blob.as_slice(), b"sf100"],
            )
            .unwrap();
        assert_eq!(s2.deferred_count, 0);
        assert_eq!(dev.load_page_blob("pg_def2").unwrap(), newer_blob);
        assert_eq!(
            dev.sync_read_system_fields("Page", "pg_def2").unwrap().as_deref(),
            Some(b"sf200".as_slice())
        );
    }

    #[test]
    fn remote_page_missing_strokes_hash_is_rejected_and_reset_preserves_account_fingerprint() {
        let dev = Storage::open(":memory:").unwrap();
        dev.sync_set_state("icloud_account_fingerprint_v1", b"acct_A")
            .unwrap();
        dev.sync_set_state("ck_sync_engine_state_v1", b"tok_1")
            .unwrap();
        dev.sync_reset_cloud_metadata(false).unwrap();
        assert_eq!(
            dev.sync_get_state("icloud_account_fingerprint_v1").unwrap().as_deref(),
            Some(b"acct_A".as_slice())
        );
        assert!(dev.sync_get_state("ck_sync_engine_state_v1").unwrap().is_none());

        let nb = dev
            .create_notebook(
                "Protected",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        let valid_blob = make_valid_blob(42.0);
        dev.save_page_blob(&nb.first_page_id, &valid_blob).unwrap();
        let missing_hash_payload = serde_json::to_string(&PagePayload {
            notebook_id: nb.id.clone(),
            order_rank: rank_from_index(0),
            surface: 0,
            template: 0,
            width_pt: 612.0,
            height_pt: 792.0,
            right_margin_pt: 0.0,
            pdf_asset_id: None,
            pdf_page_index: None,
            updated_at: 500,
            updated_at_ms: 500_000,
            strokes_hash: String::new(),
        })
        .unwrap();
        assert!(
            dev.sync_apply_remote_batch(
                &[RemoteSyncChange {
                    record_type: "Page".into(),
                    record_id: nb.first_page_id.clone(),
                    is_deleted: false,
                    payload_json: missing_hash_payload,
                    blob_index: None,
                    system_fields_index: None,
                }],
                &[],
            )
            .is_err()
        );
        assert_eq!(dev.load_page_blob(&nb.first_page_id).unwrap(), valid_blob);
    }

    #[test]
    fn dirty_scratch_paper_resurrects_notebook_on_remote_notebook_delete() {
        let dev = Storage::open(":memory:").unwrap();
        let nb = dev
            .create_notebook(
                "Synced NB",
                None,
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Blank,
            )
            .unwrap();
        // Mark notebook and page as already pushed (clean).
        for ch in dev.sync_pending_changes(50).unwrap() {
            dev.sync_mark_pushed(
                &ch.record_type,
                &ch.record_id,
                ch.local_revision,
                ch.blob_hash.as_deref(),
                Some(b"sf_clean"),
            )
            .unwrap();
        }
        // Now user writes ONLY on Scratch Paper (dirty scratch under clean notebook).
        let scratch_blob = make_valid_blob(77.0);
        dev.upsert_scratch_sheet(&nb.id, 396.0, 612.0, &scratch_blob)
            .unwrap();

        // Remote delete arrives for the notebook AND scratch sheet -> edit wins over delete!
        dev.sync_apply_remote_batch(
            &[
                RemoteSyncChange {
                    record_type: "Notebook".into(),
                    record_id: nb.id.clone(),
                    is_deleted: true,
                    payload_json: String::new(),
                    blob_index: None,
                    system_fields_index: None,
                },
                RemoteSyncChange {
                    record_type: "ScratchSheet".into(),
                    record_id: format!("scr_{}", nb.id),
                    is_deleted: true,
                    payload_json: String::new(),
                    blob_index: None,
                    system_fields_index: None,
                },
            ],
            &[],
        )
        .unwrap();

        assert!(dev.get_notebook(&nb.id).unwrap().is_some());
        assert_eq!(
            dev.get_scratch_sheet_blob(&nb.id).unwrap().as_deref(),
            Some(scratch_blob.as_slice())
        );
    }
}
