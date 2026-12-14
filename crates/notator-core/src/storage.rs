use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::sqlite::SqliteDb;
use crate::types::{NotatorPaperSurface, NotatorPaperTemplate};

pub const DEFAULT_PAGE_WIDTH_PT: f32 = 612.0;
pub const DEFAULT_PAGE_HEIGHT_PT: f32 = 792.0;

static ID_SEQ: AtomicU64 = AtomicU64::new(1);

pub(crate) fn now_unix_sec() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs() as i64)
}

pub(crate) fn is_in_memory_db_path(db_path: &str) -> bool {
    let trimmed = db_path.trim();
    trimmed.is_empty()
        || trimmed == ":memory:"
        || (trimmed.starts_with("file:") && trimmed.contains("mode=memory"))
}

/// Atomically persists a page's stroke blob and updates both `pages.updated_at`
/// and its parent `notebooks.updated_at` within a single `BEGIN IMMEDIATE` transaction.
pub(crate) fn save_page_blob_on_db(
    db: &SqliteDb,
    page_id: &str,
    blob: &[u8],
    now: i64,
) -> Result<bool, String> {
    db.exec("BEGIN IMMEDIATE")?;
    let res = (|| -> Result<bool, String> {
        let mut stmt = db.prepare(
            "UPDATE pages SET strokes_blob = ?1, updated_at = ?2 WHERE id = ?3",
        )?;
        stmt.bind_blob(1, blob)?;
        stmt.bind_i64(2, now)?;
        stmt.bind_text(3, page_id)?;
        stmt.execute()?;
        let changed = db.changes() > 0;
        if changed {
            let mut nb_stmt = db.prepare(
                "UPDATE notebooks
                 SET updated_at = MAX(updated_at, ?1)
                 WHERE id = (SELECT notebook_id FROM pages WHERE id = ?2)",
            )?;
            nb_stmt.bind_i64(1, now)?;
            nb_stmt.bind_text(2, page_id)?;
            nb_stmt.execute()?;
        }
        Ok(changed)
    })();

    match res {
        Ok(changed) => {
            if let Err(e) = db.exec("COMMIT") {
                let _ = db.exec("ROLLBACK");
                return Err(e);
            }
            Ok(changed)
        }
        Err(e) => {
            let _ = db.exec("ROLLBACK");
            Err(e)
        }
    }
}

fn generate_id(prefix: &str) -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0u128, |d| d.as_nanos()) as u64;
    let seq = ID_SEQ.fetch_add(1, Ordering::Relaxed);
    // SplitMix64 avalanche for collision-free hex IDs without extra crate deps.
    let mut z = nanos.wrapping_add(seq.wrapping_mul(0x9E37_79B9_7F4A_7C15));
    z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    z ^= z >> 31;
    format!("{prefix}_{z:016x}{seq:04x}")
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
    db: SqliteDb,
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

        // Older databases keep their original media sizes and start without a margin.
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

    // ---- Folders ----

    pub fn create_folder(&self, name: &str) -> Result<FolderInfo, String> {
        let id = generate_id("fld");
        let now = now_unix_sec();
        let trimmed = name.trim();
        let final_name = if trimmed.is_empty() {
            "Untitled Folder"
        } else {
            trimmed
        };
        let mut stmt = self.db.prepare(
            "INSERT INTO folders (id, name, created_at, updated_at) VALUES (?1, ?2, ?3, ?4)",
        )?;
        stmt.bind_text(1, &id)?;
        stmt.bind_text(2, final_name)?;
        stmt.bind_i64(3, now)?;
        stmt.bind_i64(4, now)?;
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
        let mut stmt = self
            .db
            .prepare("UPDATE folders SET name = ?1, updated_at = ?2 WHERE id = ?3")?;
        stmt.bind_text(1, new_name.trim())?;
        stmt.bind_i64(2, now)?;
        stmt.bind_text(3, folder_id)?;
        stmt.execute()?;
        Ok(self.db.changes() > 0)
    }

    pub fn delete_folder(&self, folder_id: &str) -> Result<bool, String> {
        let mut stmt = self.db.prepare("DELETE FROM folders WHERE id = ?1")?;
        stmt.bind_text(1, folder_id)?;
        stmt.execute()?;
        Ok(self.db.changes() > 0)
    }

    pub fn list_folders(&self) -> Result<Vec<FolderInfo>, String> {
        let mut stmt = self.db.prepare(
            "SELECT f.id, f.name, f.created_at, f.updated_at, COUNT(n.id)
             FROM folders f
             LEFT JOIN notebooks n ON n.folder_id = f.id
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
        // Return existing tag if name already exists (idempotent).
        {
            let mut check = self
                .db
                .prepare("SELECT id, name FROM tags WHERE LOWER(name) = LOWER(?1)")?;
            check.bind_text(1, clean)?;
            if check.step()? {
                let id = check.col_text(0);
                let existing_name = check.col_text(1);
                let count = self.tag_notebook_count(&id)?;
                return Ok(TagInfo {
                    id,
                    name: existing_name,
                    notebook_count: count,
                });
            }
        }
        let id = generate_id("tag");
        let mut stmt = self
            .db
            .prepare("INSERT INTO tags (id, name) VALUES (?1, ?2)")?;
        stmt.bind_text(1, &id)?;
        stmt.bind_text(2, clean)?;
        stmt.execute()?;
        Ok(TagInfo {
            id,
            name: clean.to_string(),
            notebook_count: 0,
        })
    }

    fn tag_notebook_count(&self, tag_id: &str) -> Result<u32, String> {
        let mut stmt = self
            .db
            .prepare("SELECT COUNT(*) FROM notebook_tags WHERE tag_id = ?1")?;
        stmt.bind_text(1, tag_id)?;
        if stmt.step()? {
            Ok(stmt.col_i64(0).max(0) as u32)
        } else {
            Ok(0)
        }
    }

    pub fn delete_tag(&self, tag_id: &str) -> Result<bool, String> {
        let mut stmt = self.db.prepare("DELETE FROM tags WHERE id = ?1")?;
        stmt.bind_text(1, tag_id)?;
        stmt.execute()?;
        Ok(self.db.changes() > 0)
    }

    pub fn list_tags(&self) -> Result<Vec<TagInfo>, String> {
        let mut stmt = self.db.prepare(
            "SELECT t.id, t.name, COUNT(nt.notebook_id)
             FROM tags t
             LEFT JOIN notebook_tags nt ON nt.tag_id = t.id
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
        let mut stmt = self.db.prepare(
            "INSERT OR IGNORE INTO notebook_tags (notebook_id, tag_id) VALUES (?1, ?2)",
        )?;
        stmt.bind_text(1, notebook_id)?;
        stmt.bind_text(2, tag_id)?;
        stmt.execute()?;
        Ok(true)
    }

    pub fn remove_notebook_tag(&self, notebook_id: &str, tag_id: &str) -> Result<bool, String> {
        let mut stmt = self
            .db
            .prepare("DELETE FROM notebook_tags WHERE notebook_id = ?1 AND tag_id = ?2")?;
        stmt.bind_text(1, notebook_id)?;
        stmt.bind_text(2, tag_id)?;
        stmt.execute()?;
        Ok(self.db.changes() > 0)
    }

    fn tags_for_notebook(&self, notebook_id: &str) -> Result<Vec<TagRef>, String> {
        let mut stmt = self.db.prepare(
            "SELECT t.id, t.name
             FROM tags t
             INNER JOIN notebook_tags nt ON nt.tag_id = t.id
             WHERE nt.notebook_id = ?1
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
                "INSERT INTO notebooks (id, title, folder_id, is_pinned, created_at, updated_at)
                 VALUES (?1, ?2, ?3, 0, ?4, ?5)",
            )?;
            nb_stmt.bind_text(1, &nb_id)?;
            nb_stmt.bind_text(2, final_title)?;
            nb_stmt.bind_opt_text(3, folder_id)?;
            nb_stmt.bind_i64(4, now)?;
            nb_stmt.bind_i64(5, now)?;
            nb_stmt.execute()?;

            let mut pg_stmt = self.db.prepare(
                "INSERT INTO pages (id, notebook_id, page_index, surface, template, width_pt, height_pt, updated_at, strokes_blob)
                 VALUES (?1, ?2, 0, ?3, ?4, ?5, ?6, ?7, ?8)",
            )?;
            pg_stmt.bind_text(1, &page_id)?;
            pg_stmt.bind_text(2, &nb_id)?;
            pg_stmt.bind_i64(3, surface as i64)?;
            pg_stmt.bind_i64(4, template as i64)?;
            pg_stmt.bind_f64(5, w as f64)?;
            pg_stmt.bind_f64(6, h as f64)?;
            pg_stmt.bind_i64(7, now)?;
            pg_stmt.bind_blob(8, &[])?;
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
        let mut sql = String::from(
            "SELECT n.id, n.title, n.folder_id, n.is_pinned, n.created_at, n.updated_at
             FROM notebooks n",
        );
        if tag_id.is_some() {
            sql.push_str(" INNER JOIN notebook_tags nt ON nt.notebook_id = n.id");
        }
        let mut conditions: Vec<&str> = Vec::new();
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
        if !conditions.is_empty() {
            sql.push_str(" WHERE ");
            sql.push_str(&conditions.join(" AND "));
        }
        sql.push_str(" ORDER BY n.is_pinned DESC, n.updated_at DESC");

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

        let mut rows = Vec::new();
        while stmt.step()? {
            rows.push((
                stmt.col_text(0),
                stmt.col_text(1),
                stmt.col_opt_text(2),
                stmt.col_i64(3) != 0,
                stmt.col_i64(4),
                stmt.col_i64(5),
            ));
        }
        drop(stmt);

        let mut out = Vec::with_capacity(rows.len());
        for (id, title, fid, is_pinned, created_at, updated_at) in rows {
            let pages = self.list_pages(&id)?;
            let first = pages.first();
            let tags = self.tags_for_notebook(&id)?;
            out.push(NotebookSummary {
                id,
                title,
                folder_id: fid,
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
            });
        }
        Ok(out)
    }

    pub fn get_notebook(&self, notebook_id: &str) -> Result<Option<NotebookDetail>, String> {
        let mut stmt = self.db.prepare(
            "SELECT id, title, folder_id, is_pinned, created_at, updated_at
             FROM notebooks WHERE id = ?1",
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
        let mut stmt = self
            .db
            .prepare("UPDATE notebooks SET title = ?1, updated_at = ?2 WHERE id = ?3")?;
        stmt.bind_text(1, new_title.trim())?;
        stmt.bind_i64(2, now)?;
        stmt.bind_text(3, notebook_id)?;
        stmt.execute()?;
        Ok(self.db.changes() > 0)
    }

    pub fn set_notebook_pinned(&self, notebook_id: &str, pinned: bool) -> Result<bool, String> {
        let now = now_unix_sec();
        let mut stmt = self
            .db
            .prepare("UPDATE notebooks SET is_pinned = ?1, updated_at = ?2 WHERE id = ?3")?;
        stmt.bind_i64(1, i64::from(pinned))?;
        stmt.bind_i64(2, now)?;
        stmt.bind_text(3, notebook_id)?;
        stmt.execute()?;
        Ok(self.db.changes() > 0)
    }

    pub fn move_notebook_folder(
        &self,
        notebook_id: &str,
        folder_id: Option<&str>,
    ) -> Result<bool, String> {
        let now = now_unix_sec();
        let mut stmt = self
            .db
            .prepare("UPDATE notebooks SET folder_id = ?1, updated_at = ?2 WHERE id = ?3")?;
        stmt.bind_opt_text(1, folder_id)?;
        stmt.bind_i64(2, now)?;
        stmt.bind_text(3, notebook_id)?;
        stmt.execute()?;
        Ok(self.db.changes() > 0)
    }

    pub fn duplicate_notebook(&self, notebook_id: &str) -> Result<NotebookSummary, String> {
        let orig = self
            .get_notebook(notebook_id)?
            .ok_or_else(|| "notebook not found".to_string())?;
        let new_nb_id = generate_id("nb");
        let now = now_unix_sec();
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
                "INSERT INTO notebooks (id, title, folder_id, is_pinned, created_at, updated_at)
                 VALUES (?1, ?2, ?3, 0, ?4, ?5)",
            )?;
            nb_stmt.bind_text(1, &new_nb_id)?;
            nb_stmt.bind_text(2, &new_title)?;
            nb_stmt.bind_opt_text(3, orig.folder_id.as_deref())?;
            nb_stmt.bind_i64(4, now)?;
            nb_stmt.bind_i64(5, now)?;
            nb_stmt.execute()?;

            for tag in &orig.tags {
                let mut t_stmt = self.db.prepare(
                    "INSERT OR IGNORE INTO notebook_tags (notebook_id, tag_id) VALUES (?1, ?2)",
                )?;
                t_stmt.bind_text(1, &new_nb_id)?;
                t_stmt.bind_text(2, &tag.id)?;
                t_stmt.execute()?;
            }

            for (idx, (p, blob)) in page_blobs.iter().enumerate() {
                let new_pg_id = generate_id("pg");
                if idx == 0 {
                    first_page_id = new_pg_id.clone();
                }
                let mut p_stmt = self.db.prepare(
                    "INSERT INTO pages (id, notebook_id, page_index, surface, template, width_pt, height_pt, updated_at, strokes_blob, pdf_asset_id, pdf_page_index, right_margin_pt)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)",
                )?;
                p_stmt.bind_text(1, &new_pg_id)?;
                p_stmt.bind_text(2, &new_nb_id)?;
                p_stmt.bind_i64(3, idx as i64)?;
                p_stmt.bind_i64(4, p.surface as i64)?;
                p_stmt.bind_i64(5, p.template as i64)?;
                p_stmt.bind_f64(6, p.width_pt as f64)?;
                p_stmt.bind_f64(7, p.height_pt as f64)?;
                p_stmt.bind_i64(8, now)?;
                p_stmt.bind_blob(9, blob)?;
                p_stmt.bind_opt_text(10, p.pdf_asset_id.as_deref())?;
                match p.pdf_page_index {
                    Some(pi) => p_stmt.bind_i64(11, i64::from(pi))?,
                    None => p_stmt.bind_null(11)?,
                }
                p_stmt.bind_f64(12, p.right_margin_pt as f64)?;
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
        let mut stmt = self.db.prepare("DELETE FROM notebooks WHERE id = ?1")?;
        stmt.bind_text(1, notebook_id)?;
        stmt.execute()?;
        Ok(self.db.changes() > 0)
    }

    // ---- Pages ----

    pub fn list_pages(&self, notebook_id: &str) -> Result<Vec<PageInfo>, String> {
        let mut stmt = self.db.prepare(
            "SELECT id, notebook_id, page_index, surface, template, width_pt, height_pt, updated_at, pdf_asset_id, pdf_page_index, right_margin_pt
             FROM pages WHERE notebook_id = ?1 ORDER BY page_index ASC",
        )?;
        stmt.bind_text(1, notebook_id)?;
        let mut out = Vec::new();
        while stmt.step()? {
            let pdf_page_index = if stmt.col_is_null(9) {
                None
            } else {
                Some(stmt.col_i64(9) as i32)
            };
            out.push(PageInfo {
                id: stmt.col_text(0),
                notebook_id: stmt.col_text(1),
                page_index: stmt.col_i64(2).max(0) as u32,
                surface: stmt.col_i64(3).max(0) as u32,
                template: stmt.col_i64(4).max(0) as u32,
                width_pt: stmt.col_f64(5) as f32,
                height_pt: stmt.col_f64(6) as f32,
                updated_at: stmt.col_i64(7),
                right_margin_pt: stmt.col_f64(10) as f32,
                pdf_asset_id: stmt.col_opt_text(8),
                pdf_page_index,
            });
        }
        Ok(out)
    }

    pub fn get_page_info(&self, page_id: &str) -> Result<Option<PageInfo>, String> {
        let mut stmt = self.db.prepare(
            "SELECT id, notebook_id, page_index, surface, template, width_pt, height_pt, updated_at, pdf_asset_id, pdf_page_index, right_margin_pt
             FROM pages WHERE id = ?1",
        )?;
        stmt.bind_text(1, page_id)?;
        if !stmt.step()? {
            return Ok(None);
        }
        let pdf_page_index = if stmt.col_is_null(9) {
            None
        } else {
            Some(stmt.col_i64(9) as i32)
        };
        Ok(Some(PageInfo {
            id: stmt.col_text(0),
            notebook_id: stmt.col_text(1),
            page_index: stmt.col_i64(2).max(0) as u32,
            surface: stmt.col_i64(3).max(0) as u32,
            template: stmt.col_i64(4).max(0) as u32,
            width_pt: stmt.col_f64(5) as f32,
            height_pt: stmt.col_f64(6) as f32,
            updated_at: stmt.col_i64(7),
            right_margin_pt: stmt.col_f64(10) as f32,
            pdf_asset_id: stmt.col_opt_text(8),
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
        let next_idx = {
            let mut stmt = self
                .db
                .prepare("SELECT COALESCE(MAX(page_index) + 1, 0) FROM pages WHERE notebook_id = ?1")?;
            stmt.bind_text(1, notebook_id)?;
            if stmt.step()? {
                stmt.col_i64(0).max(0) as u32
            } else {
                0
            }
        };

        let id = generate_id("pg");
        let mut stmt = self.db.prepare(
            "INSERT INTO pages (id, notebook_id, page_index, surface, template, width_pt, height_pt, updated_at, strokes_blob, pdf_asset_id, pdf_page_index)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
        )?;
        stmt.bind_text(1, &id)?;
        stmt.bind_text(2, notebook_id)?;
        stmt.bind_i64(3, next_idx as i64)?;
        stmt.bind_i64(4, surface as i64)?;
        stmt.bind_i64(5, template as i64)?;
        stmt.bind_f64(6, w as f64)?;
        stmt.bind_f64(7, h as f64)?;
        stmt.bind_i64(8, now)?;
        stmt.bind_blob(9, &[])?;
        stmt.bind_opt_text(10, norm_asset.as_deref())?;
        match norm_idx {
            Some(pi) => stmt.bind_i64(11, i64::from(pi))?,
            None => stmt.bind_null(11)?,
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
        let mut stmt = self.db.prepare(
            "UPDATE pages SET pdf_asset_id = ?1, pdf_page_index = ?2, updated_at = ?3 WHERE id = ?4",
        )?;
        stmt.bind_opt_text(1, norm_asset.as_deref())?;
        match norm_idx {
            Some(pi) => stmt.bind_i64(2, i64::from(pi))?,
            None => stmt.bind_null(2)?,
        }
        stmt.bind_i64(3, now)?;
        stmt.bind_text(4, page_id)?;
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
        let mut stmt = self.db.prepare("DELETE FROM pages WHERE id = ?1")?;
        stmt.bind_text(1, page_id)?;
        stmt.execute()?;
        let deleted = self.db.changes() > 0;
        if deleted {
            // Re-compact page indices cleanly.
            let remaining = self.list_pages(&info.notebook_id)?;
            for (i, p) in remaining.iter().enumerate() {
                let mut upd = self
                    .db
                    .prepare("UPDATE pages SET page_index = ?1 WHERE id = ?2")?;
                upd.bind_i64(1, i as i64)?;
                upd.bind_text(2, &p.id)?;
                upd.execute()?;
            }
            self.touch_notebook(&info.notebook_id, now_unix_sec())?;
        }
        Ok(deleted)
    }

    pub fn extend_right_margin(&self, page_id: &str, margin_pt: f32) -> Result<bool, String> {
        if !margin_pt.is_finite() || margin_pt <= 0.0 {
            return Err("invalid margin width".into());
        }
        // Never shrink over existing ink. Keep the media box portable at 1 PDF unit per point.
        let mut stmt = self.db.prepare(
            "UPDATE pages SET right_margin_pt = ?1, updated_at = ?2
             WHERE id = ?3 AND right_margin_pt < ?1 AND width_pt + ?1 <= 14400",
        )?;
        stmt.bind_f64(1, margin_pt as f64)?;
        stmt.bind_i64(2, now_unix_sec())?;
        stmt.bind_text(3, page_id)?;
        stmt.execute()?;
        Ok(self.db.changes() > 0)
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
             updated_at = ?3 WHERE notebook_id = ?4",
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
        stmt.execute()?;
        Ok(self.db.changes() > 0)
    }

    pub fn set_page_appearance(
        &self,
        page_id: &str,
        surface: NotatorPaperSurface,
        template: NotatorPaperTemplate,
    ) -> Result<bool, String> {
        let now = now_unix_sec();
        let mut stmt = self.db.prepare(
            "UPDATE pages SET surface = ?1, template = ?2, updated_at = ?3 WHERE id = ?4",
        )?;
        stmt.bind_i64(1, surface as i64)?;
        stmt.bind_i64(2, template as i64)?;
        stmt.bind_i64(3, now)?;
        stmt.bind_text(4, page_id)?;
        stmt.execute()?;
        Ok(self.db.changes() > 0)
    }

    pub fn load_page_blob(&self, page_id: &str) -> Result<Vec<u8>, String> {
        let mut stmt = self
            .db
            .prepare("SELECT strokes_blob FROM pages WHERE id = ?1")?;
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

    fn touch_notebook(&self, notebook_id: &str, now: i64) -> Result<(), String> {
        let mut stmt = self
            .db
            .prepare("UPDATE notebooks SET updated_at = ?1 WHERE id = ?2")?;
        stmt.bind_i64(1, now)?;
        stmt.bind_text(2, notebook_id)?;
        stmt.execute()?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
}
