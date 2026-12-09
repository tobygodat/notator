//! Minimal, safe RAII wrapper over system `libsqlite3`.
//!
//! Linking directly against system `-lsqlite3` avoids C compilation during Linux -> `aarch64-apple-ios`
//! cross-compilation because both Linux and Apple's iPhoneOS/iPhoneSimulator SDKs ship `libsqlite3`.

use std::ffi::{CStr, CString, c_char, c_double, c_int, c_void};
use std::ptr;

#[repr(C)]
struct Sqlite3Raw {
    _private: [u8; 0],
}

#[repr(C)]
struct Sqlite3StmtRaw {
    _private: [u8; 0],
}

const SQLITE_OK: c_int = 0;
const SQLITE_ROW: c_int = 100;
const SQLITE_DONE: c_int = 101;
const SQLITE_OPEN_READWRITE: c_int = 0x0000_0002;
const SQLITE_OPEN_CREATE: c_int = 0x0000_0004;
const SQLITE_NULL: c_int = 5;

type DestructorFn = Option<unsafe extern "C" fn(*mut c_void)>;

fn sqlite_transient() -> DestructorFn {
    // SQLITE_TRANSIENT is defined in sqlite3.h as ((sqlite3_destructor_type)-1).
    unsafe { std::mem::transmute::<isize, DestructorFn>(-1isize) }
}

#[link(name = "sqlite3")]
unsafe extern "C" {
    fn sqlite3_open_v2(
        filename: *const c_char,
        pp_db: *mut *mut Sqlite3Raw,
        flags: c_int,
        z_vfs: *const c_char,
    ) -> c_int;
    fn sqlite3_close_v2(db: *mut Sqlite3Raw) -> c_int;
    fn sqlite3_busy_timeout(db: *mut Sqlite3Raw, ms: c_int) -> c_int;
    fn sqlite3_exec(
        db: *mut Sqlite3Raw,
        sql: *const c_char,
        callback: Option<unsafe extern "C" fn()>,
        arg: *mut c_void,
        errmsg: *mut *mut c_char,
    ) -> c_int;
    fn sqlite3_free(ptr: *mut c_void);
    fn sqlite3_errmsg(db: *mut Sqlite3Raw) -> *const c_char;
    fn sqlite3_prepare_v2(
        db: *mut Sqlite3Raw,
        z_sql: *const c_char,
        n_byte: c_int,
        pp_stmt: *mut *mut Sqlite3StmtRaw,
        pz_tail: *mut *const c_char,
    ) -> c_int;
    fn sqlite3_step(stmt: *mut Sqlite3StmtRaw) -> c_int;
    fn sqlite3_finalize(stmt: *mut Sqlite3StmtRaw) -> c_int;
    fn sqlite3_bind_text(
        stmt: *mut Sqlite3StmtRaw,
        idx: c_int,
        val: *const c_char,
        n: c_int,
        destructor: DestructorFn,
    ) -> c_int;
    fn sqlite3_bind_blob(
        stmt: *mut Sqlite3StmtRaw,
        idx: c_int,
        val: *const c_void,
        n: c_int,
        destructor: DestructorFn,
    ) -> c_int;
    fn sqlite3_bind_int64(stmt: *mut Sqlite3StmtRaw, idx: c_int, val: i64) -> c_int;
    fn sqlite3_bind_double(stmt: *mut Sqlite3StmtRaw, idx: c_int, val: c_double) -> c_int;
    fn sqlite3_bind_null(stmt: *mut Sqlite3StmtRaw, idx: c_int) -> c_int;
    fn sqlite3_column_type(stmt: *mut Sqlite3StmtRaw, col: c_int) -> c_int;
    fn sqlite3_column_text(stmt: *mut Sqlite3StmtRaw, col: c_int) -> *const u8;
    fn sqlite3_column_blob(stmt: *mut Sqlite3StmtRaw, col: c_int) -> *const c_void;
    fn sqlite3_column_bytes(stmt: *mut Sqlite3StmtRaw, col: c_int) -> c_int;
    fn sqlite3_column_int64(stmt: *mut Sqlite3StmtRaw, col: c_int) -> i64;
    fn sqlite3_column_double(stmt: *mut Sqlite3StmtRaw, col: c_int) -> c_double;
    fn sqlite3_changes(db: *mut Sqlite3Raw) -> c_int;
}

pub struct SqliteDb {
    raw: *mut Sqlite3Raw,
}

impl SqliteDb {
    pub fn open(path: &str) -> Result<Self, String> {
        let c_path = CString::new(path).map_err(|_| "db path contains interior NUL".to_string())?;
        let mut raw: *mut Sqlite3Raw = ptr::null_mut();
        let rc = unsafe {
            sqlite3_open_v2(
                c_path.as_ptr(),
                &mut raw,
                SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
                ptr::null(),
            )
        };
        if rc != SQLITE_OK || raw.is_null() {
            let msg = if !raw.is_null() {
                let err = unsafe { CStr::from_ptr(sqlite3_errmsg(raw)) }
                    .to_string_lossy()
                    .into_owned();
                unsafe {
                    sqlite3_close_v2(raw);
                }
                err
            } else {
                format!("sqlite3_open_v2 failed with code {rc}")
            };
            return Err(msg);
        }
        unsafe {
            sqlite3_busy_timeout(raw, 5000);
        }
        Ok(Self { raw })
    }

    pub fn last_error(&self) -> String {
        unsafe {
            let p = sqlite3_errmsg(self.raw);
            if p.is_null() {
                "unknown sqlite error".to_string()
            } else {
                CStr::from_ptr(p).to_string_lossy().into_owned()
            }
        }
    }

    pub fn exec(&self, sql: &str) -> Result<(), String> {
        let c_sql = CString::new(sql).map_err(|_| "sql contains interior NUL".to_string())?;
        let mut errmsg: *mut c_char = ptr::null_mut();
        let rc = unsafe {
            sqlite3_exec(
                self.raw,
                c_sql.as_ptr(),
                None,
                ptr::null_mut(),
                &mut errmsg,
            )
        };
        if rc != SQLITE_OK {
            let msg = if !errmsg.is_null() {
                let s = unsafe { CStr::from_ptr(errmsg) }
                    .to_string_lossy()
                    .into_owned();
                unsafe {
                    sqlite3_free(errmsg.cast());
                }
                s
            } else {
                self.last_error()
            };
            return Err(msg);
        }
        Ok(())
    }

    pub fn prepare(&self, sql: &str) -> Result<SqliteStmt<'_>, String> {
        let mut stmt: *mut Sqlite3StmtRaw = ptr::null_mut();
        let rc = unsafe {
            sqlite3_prepare_v2(
                self.raw,
                sql.as_ptr().cast(),
                sql.len() as c_int,
                &mut stmt,
                ptr::null_mut(),
            )
        };
        if rc != SQLITE_OK || stmt.is_null() {
            return Err(format!("sqlite prepare failed: {}", self.last_error()));
        }
        Ok(SqliteStmt { db: self, raw: stmt })
    }

    pub fn changes(&self) -> usize {
        unsafe { sqlite3_changes(self.raw).max(0) as usize }
    }
}

impl Drop for SqliteDb {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe {
                sqlite3_close_v2(self.raw);
            }
            self.raw = ptr::null_mut();
        }
    }
}

pub struct SqliteStmt<'db> {
    db: &'db SqliteDb,
    raw: *mut Sqlite3StmtRaw,
}

impl<'db> SqliteStmt<'db> {
    pub fn bind_text(&mut self, idx: i32, val: &str) -> Result<(), String> {
        let rc = unsafe {
            sqlite3_bind_text(
                self.raw,
                idx,
                val.as_ptr().cast(),
                val.len() as c_int,
                sqlite_transient(),
            )
        };
        if rc != SQLITE_OK {
            return Err(self.db.last_error());
        }
        Ok(())
    }

    pub fn bind_opt_text(&mut self, idx: i32, val: Option<&str>) -> Result<(), String> {
        match val {
            Some(s) => self.bind_text(idx, s),
            None => self.bind_null(idx),
        }
    }

    pub fn bind_blob(&mut self, idx: i32, val: &[u8]) -> Result<(), String> {
        // SQLite treats a NULL data pointer as SQL NULL even when n == 0;
        // use a valid non-null static byte pointer so empty slices bind as X''.
        static EMPTY_SENTINEL: [u8; 1] = [0];
        let ptr = if val.is_empty() {
            EMPTY_SENTINEL.as_ptr().cast()
        } else {
            val.as_ptr().cast()
        };
        let rc = unsafe {
            sqlite3_bind_blob(
                self.raw,
                idx,
                ptr,
                val.len() as c_int,
                sqlite_transient(),
            )
        };
        if rc != SQLITE_OK {
            return Err(self.db.last_error());
        }
        Ok(())
    }

    pub fn bind_i64(&mut self, idx: i32, val: i64) -> Result<(), String> {
        let rc = unsafe { sqlite3_bind_int64(self.raw, idx, val) };
        if rc != SQLITE_OK {
            return Err(self.db.last_error());
        }
        Ok(())
    }

    pub fn bind_f64(&mut self, idx: i32, val: f64) -> Result<(), String> {
        let rc = unsafe { sqlite3_bind_double(self.raw, idx, val) };
        if rc != SQLITE_OK {
            return Err(self.db.last_error());
        }
        Ok(())
    }

    pub fn bind_null(&mut self, idx: i32) -> Result<(), String> {
        let rc = unsafe { sqlite3_bind_null(self.raw, idx) };
        if rc != SQLITE_OK {
            return Err(self.db.last_error());
        }
        Ok(())
    }

    /// Advances statement. Returns `Ok(true)` when a row is ready, `Ok(false)` when done.
    pub fn step(&mut self) -> Result<bool, String> {
        let rc = unsafe { sqlite3_step(self.raw) };
        match rc {
            SQLITE_ROW => Ok(true),
            SQLITE_DONE => Ok(false),
            _ => Err(self.db.last_error()),
        }
    }

    pub fn execute(mut self) -> Result<(), String> {
        let _ = self.step()?;
        Ok(())
    }

    pub fn col_is_null(&self, col: i32) -> bool {
        unsafe { sqlite3_column_type(self.raw, col) == SQLITE_NULL }
    }

    pub fn col_text(&self, col: i32) -> String {
        if self.col_is_null(col) {
            return String::new();
        }
        unsafe {
            let ptr = sqlite3_column_text(self.raw, col);
            let len = sqlite3_column_bytes(self.raw, col).max(0) as usize;
            if ptr.is_null() || len == 0 {
                return String::new();
            }
            let slice = std::slice::from_raw_parts(ptr, len);
            String::from_utf8_lossy(slice).into_owned()
        }
    }

    pub fn col_opt_text(&self, col: i32) -> Option<String> {
        if self.col_is_null(col) {
            None
        } else {
            Some(self.col_text(col))
        }
    }

    pub fn col_blob(&self, col: i32) -> Vec<u8> {
        if self.col_is_null(col) {
            return Vec::new();
        }
        unsafe {
            let ptr = sqlite3_column_blob(self.raw, col);
            let len = sqlite3_column_bytes(self.raw, col).max(0) as usize;
            if ptr.is_null() || len == 0 {
                return Vec::new();
            }
            std::slice::from_raw_parts(ptr.cast::<u8>(), len).to_vec()
        }
    }

    pub fn col_i64(&self, col: i32) -> i64 {
        unsafe { sqlite3_column_int64(self.raw, col) }
    }

    pub fn col_f64(&self, col: i32) -> f64 {
        unsafe { sqlite3_column_double(self.raw, col) }
    }
}

impl Drop for SqliteStmt<'_> {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe {
                sqlite3_finalize(self.raw);
            }
            self.raw = ptr::null_mut();
        }
    }
}
