//! Panic-safe, null-checked C ABI matching `include/notator_core.h`.

use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;

use serde::Serialize;

use crate::document::NotatorEngine;
use crate::shape::ShapeSnapOptions;
use crate::sync::RemoteSyncChange;
use crate::types::{
    NotatorBrushConfig, NotatorEstimationUpdateResult, NotatorInkVertex, NotatorInputSample,
    NotatorPaperSurface, NotatorPaperTemplate, NotatorPoint2D, NotatorRect, NotatorRenderPass,
    NotatorStrokeUpdateResult,
};

#[repr(C)]
pub struct NotatorByteBuf {
    pub ptr: *mut u8,
    pub len: usize,
    pub cap: usize,
    pub found: u8,
    pub _pad: [u8; 7],
}

impl NotatorByteBuf {
    const NONE: Self = Self {
        ptr: ptr::null_mut(),
        len: 0,
        cap: 0,
        found: 0,
        _pad: [0; 7],
    };

    fn from_vec(mut v: Vec<u8>) -> Self {
        let len = v.len();
        let cap = v.capacity();
        let ptr = if cap == 0 {
            ptr::null_mut()
        } else {
            let p = v.as_mut_ptr();
            std::mem::forget(v);
            p
        };
        Self {
            ptr,
            len,
            cap,
            found: 1,
            _pad: [0; 7],
        }
    }
}

#[repr(C)]
pub struct NotatorBlobSlice {
    pub ptr: *const u8,
    pub len: usize,
}

unsafe fn checked_opt_bytes<'a>(ptr: *const u8, len: usize) -> Result<Option<&'a [u8]>, &'static str> {
    if ptr.is_null() {
        if len > 0 {
            return Err("null byte buffer pointer with non-zero length");
        }
        return Ok(None);
    }
    if len == 0 {
        return Ok(Some(&[]));
    }
    Ok(Some(unsafe { std::slice::from_raw_parts(ptr, len) }))
}

unsafe fn cstr_to_str<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().ok()
}

fn string_to_c(s: String) -> *mut c_char {
    // Strip any stray interior NULs so CString::new never fails unexpectedly.
    let sanitized = if s.as_bytes().contains(&0) {
        s.replace('\0', "")
    } else {
        s
    };
    CString::new(sanitized)
        .map(CString::into_raw)
        .unwrap_or(ptr::null_mut())
}

fn to_json_c<T: Serialize>(engine: &mut NotatorEngine, val: Result<T, String>) -> *mut c_char {
    match val {
        Ok(v) => match serde_json::to_string(&v) {
            Ok(s) => string_to_c(s),
            Err(e) => {
                engine.set_error(format!("json encode failed: {e}"));
                ptr::null_mut()
            }
        },
        Err(e) => {
            engine.set_error(e);
            ptr::null_mut()
        }
    }
}

fn guarded<T, F>(default: T, f: F) -> T
where
    F: FnOnce() -> T,
{
    catch_unwind(AssertUnwindSafe(f)).unwrap_or(default)
}

// ============================================================================
// Lifecycle & Error Handling
// ============================================================================

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_engine_new(db_path: *const c_char) -> *mut NotatorEngine {
    guarded(ptr::null_mut(), || {
        let Some(path) = (unsafe { cstr_to_str(db_path) }) else {
            return ptr::null_mut();
        };
        match NotatorEngine::new(path) {
            Ok(engine) => Box::into_raw(Box::new(engine)),
            Err(_) => ptr::null_mut(),
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_engine_free(engine: *mut NotatorEngine) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !engine.is_null() {
            unsafe {
                drop(Box::from_raw(engine));
            }
        }
    }));
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_string_free(ptr: *mut c_char) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !ptr.is_null() {
            unsafe {
                drop(CString::from_raw(ptr));
            }
        }
    }));
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_last_error(engine: *const NotatorEngine) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_ref() }) else {
            return ptr::null_mut();
        };
        engine
            .last_error()
            .map(|e| string_to_c(e.to_string()))
            .unwrap_or(ptr::null_mut())
    })
}

// ============================================================================
// Library CRUD
// ============================================================================

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_folder_create(
    engine: *mut NotatorEngine,
    name: *const c_char,
) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let Some(name) = (unsafe { cstr_to_str(name) }) else {
            engine.set_error("invalid folder name");
            return ptr::null_mut();
        };
        let res = engine.create_folder(name);
        to_json_c(engine, res)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_folder_rename(
    engine: *mut NotatorEngine,
    folder_id: *const c_char,
    new_name: *const c_char,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let (Some(fid), Some(name)) =
            (unsafe { cstr_to_str(folder_id) }, unsafe { cstr_to_str(new_name) })
        else {
            engine.set_error("invalid folder_id or new_name");
            return false;
        };
        match engine.rename_folder(fid, name) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_folder_delete(
    engine: *mut NotatorEngine,
    folder_id: *const c_char,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(fid) = (unsafe { cstr_to_str(folder_id) }) else {
            engine.set_error("invalid folder_id");
            return false;
        };
        match engine.delete_folder(fid) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_folders_list_json(engine: *mut NotatorEngine) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let res = engine.list_folders();
        to_json_c(engine, res)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_tag_create(
    engine: *mut NotatorEngine,
    name: *const c_char,
) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let Some(name) = (unsafe { cstr_to_str(name) }) else {
            engine.set_error("invalid tag name");
            return ptr::null_mut();
        };
        let res = engine.create_tag(name);
        to_json_c(engine, res)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_tag_delete(
    engine: *mut NotatorEngine,
    tag_id: *const c_char,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(tid) = (unsafe { cstr_to_str(tag_id) }) else {
            engine.set_error("invalid tag_id");
            return false;
        };
        match engine.delete_tag(tid) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_tags_list_json(engine: *mut NotatorEngine) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let res = engine.list_tags();
        to_json_c(engine, res)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_notebook_add_tag(
    engine: *mut NotatorEngine,
    notebook_id: *const c_char,
    tag_id: *const c_char,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let (Some(nid), Some(tid)) =
            (unsafe { cstr_to_str(notebook_id) }, unsafe { cstr_to_str(tag_id) })
        else {
            engine.set_error("invalid notebook_id or tag_id");
            return false;
        };
        match engine.add_notebook_tag(nid, tid) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_notebook_remove_tag(
    engine: *mut NotatorEngine,
    notebook_id: *const c_char,
    tag_id: *const c_char,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let (Some(nid), Some(tid)) =
            (unsafe { cstr_to_str(notebook_id) }, unsafe { cstr_to_str(tag_id) })
        else {
            engine.set_error("invalid notebook_id or tag_id");
            return false;
        };
        match engine.remove_notebook_tag(nid, tid) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_notebook_create(
    engine: *mut NotatorEngine,
    title: *const c_char,
    folder_id_nullable: *const c_char,
    surface: NotatorPaperSurface,
    template_kind: NotatorPaperTemplate,
) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let title = unsafe { cstr_to_str(title) }.unwrap_or("Untitled Note");
        let folder_id = unsafe { cstr_to_str(folder_id_nullable) };
        let res = engine.create_notebook(title, folder_id, surface, template_kind);
        to_json_c(engine, res)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_notebook_create_with_size(
    engine: *mut NotatorEngine,
    title: *const c_char,
    folder_id_nullable: *const c_char,
    surface: NotatorPaperSurface,
    template_kind: NotatorPaperTemplate,
    width_pt: f32,
    height_pt: f32,
) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let title = unsafe { cstr_to_str(title) }.unwrap_or("Untitled Note");
        let folder_id = unsafe { cstr_to_str(folder_id_nullable) };
        let res = engine.create_notebook_with_size(
            title,
            folder_id,
            surface,
            template_kind,
            width_pt,
            height_pt,
        );
        to_json_c(engine, res)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_notebook_list_json(
    engine: *mut NotatorEngine,
    folder_id_nullable: *const c_char,
    tag_id_nullable: *const c_char,
    pinned_only: bool,
    search_query_nullable: *const c_char,
) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let folder_id = unsafe { cstr_to_str(folder_id_nullable) };
        let tag_id = unsafe { cstr_to_str(tag_id_nullable) };
        let search = unsafe { cstr_to_str(search_query_nullable) };
        let res = engine.list_notebooks(folder_id, tag_id, pinned_only, search);
        to_json_c(engine, res)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_notebook_get_json(
    engine: *mut NotatorEngine,
    notebook_id: *const c_char,
) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let Some(nid) = (unsafe { cstr_to_str(notebook_id) }) else {
            engine.set_error("invalid notebook_id");
            return ptr::null_mut();
        };
        match engine.get_notebook(nid) {
            Ok(Some(detail)) => to_json_c(engine, Ok(detail)),
            Ok(None) => {
                engine.set_error("notebook not found");
                ptr::null_mut()
            }
            Err(e) => {
                engine.set_error(e);
                ptr::null_mut()
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_notebook_rename(
    engine: *mut NotatorEngine,
    notebook_id: *const c_char,
    new_title: *const c_char,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let (Some(nid), Some(title)) = (
            unsafe { cstr_to_str(notebook_id) },
            unsafe { cstr_to_str(new_title) },
        ) else {
            engine.set_error("invalid notebook_id or new_title");
            return false;
        };
        match engine.rename_notebook(nid, title) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_notebook_set_pinned(
    engine: *mut NotatorEngine,
    notebook_id: *const c_char,
    pinned: bool,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(nid) = (unsafe { cstr_to_str(notebook_id) }) else {
            engine.set_error("invalid notebook_id");
            return false;
        };
        match engine.set_notebook_pinned(nid, pinned) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_notebook_move_folder(
    engine: *mut NotatorEngine,
    notebook_id: *const c_char,
    folder_id_nullable: *const c_char,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(nid) = (unsafe { cstr_to_str(notebook_id) }) else {
            engine.set_error("invalid notebook_id");
            return false;
        };
        let fid = unsafe { cstr_to_str(folder_id_nullable) };
        match engine.move_notebook_folder(nid, fid) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_notebook_duplicate(
    engine: *mut NotatorEngine,
    notebook_id: *const c_char,
) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let Some(nid) = (unsafe { cstr_to_str(notebook_id) }) else {
            engine.set_error("invalid notebook_id");
            return ptr::null_mut();
        };
        let res = engine.duplicate_notebook(nid);
        to_json_c(engine, res)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_notebook_delete(
    engine: *mut NotatorEngine,
    notebook_id: *const c_char,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(nid) = (unsafe { cstr_to_str(notebook_id) }) else {
            engine.set_error("invalid notebook_id");
            return false;
        };
        match engine.delete_notebook(nid) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_page_add(
    engine: *mut NotatorEngine,
    notebook_id: *const c_char,
    surface: NotatorPaperSurface,
    template_kind: NotatorPaperTemplate,
    width_pt: f32,
    height_pt: f32,
) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let Some(nid) = (unsafe { cstr_to_str(notebook_id) }) else {
            engine.set_error("invalid notebook_id");
            return ptr::null_mut();
        };
        let res = engine.add_page(nid, surface, template_kind, width_pt, height_pt);
        to_json_c(engine, res)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_page_add_with_pdf(
    engine: *mut NotatorEngine,
    notebook_id: *const c_char,
    surface: NotatorPaperSurface,
    template_kind: NotatorPaperTemplate,
    width_pt: f32,
    height_pt: f32,
    pdf_asset_id_nullable: *const c_char,
    pdf_page_index: i32,
) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let Some(nid) = (unsafe { cstr_to_str(notebook_id) }) else {
            engine.set_error("invalid notebook_id");
            return ptr::null_mut();
        };
        let (pdf_asset_id, pdf_idx) = match (
            unsafe { cstr_to_str(pdf_asset_id_nullable) }.filter(|s| !s.is_empty()),
            pdf_page_index,
        ) {
            (Some(asset), idx) if idx >= 0 => (Some(asset), Some(idx)),
            _ => (None, None),
        };
        let res = engine.add_page_with_pdf(
            nid,
            surface,
            template_kind,
            width_pt,
            height_pt,
            pdf_asset_id,
            pdf_idx,
        );
        to_json_c(engine, res)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_page_set_pdf_background(
    engine: *mut NotatorEngine,
    page_id: *const c_char,
    pdf_asset_id_nullable: *const c_char,
    pdf_page_index: i32,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(pid) = (unsafe { cstr_to_str(page_id) }) else {
            engine.set_error("invalid page_id");
            return false;
        };
        let (pdf_asset_id, pdf_idx) = match (
            unsafe { cstr_to_str(pdf_asset_id_nullable) }.filter(|s| !s.is_empty()),
            pdf_page_index,
        ) {
            (Some(asset), idx) if idx >= 0 => (Some(asset), Some(idx)),
            _ => (None, None),
        };
        match engine.set_page_pdf_background(pid, pdf_asset_id, pdf_idx) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_page_delete(
    engine: *mut NotatorEngine,
    page_id: *const c_char,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(pid) = (unsafe { cstr_to_str(page_id) }) else {
            engine.set_error("invalid page_id");
            return false;
        };
        match engine.delete_page(pid) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_page_extend_right_margin(
    engine: *mut NotatorEngine,
    page_id: *const c_char,
    margin_pt: f32,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(pid) = (unsafe { cstr_to_str(page_id) }) else {
            engine.set_error("invalid page_id");
            return false;
        };
        match engine.extend_right_margin(pid, margin_pt) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_notebook_set_appearance(
    engine: *mut NotatorEngine,
    notebook_id: *const c_char,
    surface: *const NotatorPaperSurface,
    template_kind: *const NotatorPaperTemplate,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(id) = (unsafe { cstr_to_str(notebook_id) }) else {
            engine.set_error("invalid notebook_id");
            return false;
        };
        let surface = unsafe { surface.as_ref() }.copied();
        let template = unsafe { template_kind.as_ref() }.copied();
        match engine.set_notebook_appearance(id, surface, template) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_page_set_appearance(
    engine: *mut NotatorEngine,
    page_id: *const c_char,
    surface: NotatorPaperSurface,
    template_kind: NotatorPaperTemplate,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(pid) = (unsafe { cstr_to_str(page_id) }) else {
            engine.set_error("invalid page_id");
            return false;
        };
        match engine.set_page_appearance(pid, surface, template_kind) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_page_open(
    engine: *mut NotatorEngine,
    page_id: *const c_char,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(pid) = (unsafe { cstr_to_str(page_id) }) else {
            engine.set_error("invalid page_id");
            return false;
        };
        match engine.open_page(pid) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_page_save(engine: *mut NotatorEngine) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        match engine.save_active_page() {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_page_save_async(engine: *mut NotatorEngine) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        match engine.enqueue_active_page_save() {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_saves_flush(engine: *mut NotatorEngine) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        match engine.flush_saves() {
            Ok(()) => true,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_saves_has_pending(engine: *const NotatorEngine) -> bool {
    guarded(false, || {
        unsafe { engine.as_ref() }.is_some_and(NotatorEngine::has_pending_saves)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_saves_last_error(engine: *const NotatorEngine) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_ref() }) else {
            return ptr::null_mut();
        };
        engine
            .last_save_error()
            .map(string_to_c)
            .unwrap_or(ptr::null_mut())
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_storage_checkpoint(engine: *mut NotatorEngine) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        match engine.checkpoint_storage() {
            Ok(()) => true,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_pdf_referenced_assets_json(
    engine: *mut NotatorEngine,
) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let res = engine.referenced_pdf_asset_ids();
        to_json_c(engine, res)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_page_reload(
    engine: *mut NotatorEngine,
    page_id: *const c_char,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(pid) = (unsafe { cstr_to_str(page_id) }) else {
            engine.set_error("invalid page_id");
            return false;
        };
        match engine.reload_cached_page(pid) {
            Ok(reloaded) => reloaded,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

// ============================================================================
// CloudKit Sync State, Assets & Remote Apply
// ============================================================================

/// # Safety
/// `buf` must have been returned by a `notator_*` function and must not be freed twice.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_byte_buf_free(buf: NotatorByteBuf) {
    guarded((), || {
        if !buf.ptr.is_null() && buf.cap > 0 {
            unsafe {
                drop(Vec::from_raw_parts(buf.ptr, buf.len, buf.cap));
            }
        }
    });
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_notebook_set_auto_blank(
    engine: *mut NotatorEngine,
    notebook_id: *const c_char,
    is_auto_blank: bool,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(nid) = (unsafe { cstr_to_str(notebook_id) }) else {
            engine.set_error("invalid notebook_id");
            return false;
        };
        match engine.set_notebook_auto_blank(nid, is_auto_blank) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_pdf_asset_upsert(
    engine: *mut NotatorEngine,
    asset_id: *const c_char,
    sha256: *const c_char,
    byte_size: i64,
    page_count: i32,
    local_state: i32,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(aid) = (unsafe { cstr_to_str(asset_id) }) else {
            engine.set_error("invalid asset_id");
            return false;
        };
        let hash = unsafe { cstr_to_str(sha256) }.unwrap_or("");
        match engine.upsert_pdf_asset(aid, hash, byte_size, page_count, local_state) {
            Ok(()) => true,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_pdf_asset_set_local_state(
    engine: *mut NotatorEngine,
    asset_id: *const c_char,
    local_state: i32,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(aid) = (unsafe { cstr_to_str(asset_id) }) else {
            engine.set_error("invalid asset_id");
            return false;
        };
        match engine.set_pdf_asset_local_state(aid, local_state) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_pdf_assets_list_json(engine: *mut NotatorEngine) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let res = engine.list_pdf_assets();
        to_json_c(engine, res)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_scratch_sheet_upsert(
    engine: *mut NotatorEngine,
    notebook_id: *const c_char,
    width_pt: f32,
    height_pt: f32,
    blob_ptr: *const u8,
    blob_len: usize,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(nid) = (unsafe { cstr_to_str(notebook_id) }) else {
            engine.set_error("invalid notebook_id");
            return false;
        };
        let blob = match unsafe { checked_opt_bytes(blob_ptr, blob_len) } {
            Ok(Some(b)) => b,
            Ok(None) => &[],
            Err(e) => {
                engine.set_error(e);
                return false;
            }
        };
        match engine.upsert_scratch_sheet(nid, width_pt, height_pt, blob) {
            Ok(()) => true,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_scratch_sheet_read_blob(
    engine: *mut NotatorEngine,
    notebook_id: *const c_char,
) -> NotatorByteBuf {
    guarded(NotatorByteBuf::NONE, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorByteBuf::NONE;
        };
        let Some(nid) = (unsafe { cstr_to_str(notebook_id) }) else {
            engine.set_error("invalid notebook_id");
            return NotatorByteBuf::NONE;
        };
        match engine.get_scratch_sheet_blob(nid) {
            Ok(Some(v)) => NotatorByteBuf::from_vec(v),
            Ok(None) => NotatorByteBuf::NONE,
            Err(e) => {
                engine.set_error(e);
                NotatorByteBuf::NONE
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_sync_set_state(
    engine: *mut NotatorEngine,
    key: *const c_char,
    data: *const u8,
    len: usize,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(k) = (unsafe { cstr_to_str(key) }) else {
            engine.set_error("invalid sync state key");
            return false;
        };
        let bytes = match unsafe { checked_opt_bytes(data, len) } {
            Ok(Some(b)) => b,
            Ok(None) => &[],
            Err(e) => {
                engine.set_error(e);
                return false;
            }
        };
        match engine.sync_set_state(k, bytes) {
            Ok(()) => true,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_sync_get_state(
    engine: *mut NotatorEngine,
    key: *const c_char,
) -> NotatorByteBuf {
    guarded(NotatorByteBuf::NONE, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorByteBuf::NONE;
        };
        let Some(k) = (unsafe { cstr_to_str(key) }) else {
            engine.set_error("invalid sync state key");
            return NotatorByteBuf::NONE;
        };
        match engine.sync_get_state(k) {
            Ok(Some(v)) => NotatorByteBuf::from_vec(v),
            Ok(None) => NotatorByteBuf::NONE,
            Err(e) => {
                engine.set_error(e);
                NotatorByteBuf::NONE
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_sync_pending_changes_json(
    engine: *mut NotatorEngine,
    limit: u32,
) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let res = engine.sync_pending_changes(limit);
        to_json_c(engine, res)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_sync_read_record_blob(
    engine: *mut NotatorEngine,
    record_type: *const c_char,
    record_id: *const c_char,
) -> NotatorByteBuf {
    guarded(NotatorByteBuf::NONE, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorByteBuf::NONE;
        };
        let Some(rtype) = (unsafe { cstr_to_str(record_type) }) else {
            engine.set_error("invalid record_type");
            return NotatorByteBuf::NONE;
        };
        let Some(rid) = (unsafe { cstr_to_str(record_id) }) else {
            engine.set_error("invalid record_id");
            return NotatorByteBuf::NONE;
        };
        match engine.sync_read_record_blob(rtype, rid) {
            Ok(Some(v)) => NotatorByteBuf::from_vec(v),
            Ok(None) => NotatorByteBuf::NONE,
            Err(e) => {
                engine.set_error(e);
                NotatorByteBuf::NONE
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_sync_read_system_fields(
    engine: *mut NotatorEngine,
    record_type: *const c_char,
    record_id: *const c_char,
) -> NotatorByteBuf {
    guarded(NotatorByteBuf::NONE, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorByteBuf::NONE;
        };
        let Some(rtype) = (unsafe { cstr_to_str(record_type) }) else {
            engine.set_error("invalid record_type");
            return NotatorByteBuf::NONE;
        };
        let Some(rid) = (unsafe { cstr_to_str(record_id) }) else {
            engine.set_error("invalid record_id");
            return NotatorByteBuf::NONE;
        };
        match engine.sync_read_system_fields(rtype, rid) {
            Ok(Some(v)) => NotatorByteBuf::from_vec(v),
            Ok(None) => NotatorByteBuf::NONE,
            Err(e) => {
                engine.set_error(e);
                NotatorByteBuf::NONE
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_sync_mark_pushed(
    engine: *mut NotatorEngine,
    record_type: *const c_char,
    record_id: *const c_char,
    pushed_local_revision: u64,
    pushed_blob_hash_nullable: *const c_char,
    system_fields_ptr: *const u8,
    system_fields_len: usize,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        let Some(rtype) = (unsafe { cstr_to_str(record_type) }) else {
            engine.set_error("invalid record_type");
            return false;
        };
        let Some(rid) = (unsafe { cstr_to_str(record_id) }) else {
            engine.set_error("invalid record_id");
            return false;
        };
        let hash = unsafe { cstr_to_str(pushed_blob_hash_nullable) }.filter(|s| !s.is_empty());
        let sf = match unsafe { checked_opt_bytes(system_fields_ptr, system_fields_len) } {
            Ok(v) => v,
            Err(e) => {
                engine.set_error(e);
                return false;
            }
        };
        match engine.sync_mark_pushed(rtype, rid, pushed_local_revision, hash, sf) {
            Ok(ok) => ok,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_sync_apply_remote_batch_json(
    engine: *mut NotatorEngine,
    changes_json: *const c_char,
    blobs: *const NotatorBlobSlice,
    blob_count: usize,
) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let Some(json_str) = (unsafe { cstr_to_str(changes_json) }) else {
            engine.set_error("invalid changes_json");
            return ptr::null_mut();
        };
        let changes: Vec<RemoteSyncChange> = match serde_json::from_str(json_str) {
            Ok(v) => v,
            Err(e) => {
                engine.set_error(format!("invalid remote batch json: {e}"));
                return ptr::null_mut();
            }
        };
        let mut blob_refs: Vec<&[u8]> = Vec::with_capacity(blob_count);
        if blob_count > 0 {
            if blobs.is_null() {
                engine.set_error("null blobs pointer with non-zero blob_count");
                return ptr::null_mut();
            }
            let raw_slices = unsafe { std::slice::from_raw_parts(blobs, blob_count) };
            for item in raw_slices {
                let slice = match unsafe { checked_opt_bytes(item.ptr, item.len) } {
                    Ok(Some(b)) => b,
                    Ok(None) => &[],
                    Err(e) => {
                        engine.set_error(e);
                        return ptr::null_mut();
                    }
                };
                blob_refs.push(slice);
            }
        }
        let res = engine.sync_apply_remote_batch(&changes, &blob_refs);
        to_json_c(engine, res)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_sync_reset_cloud_metadata(
    engine: *mut NotatorEngine,
    mark_all_dirty: bool,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        match engine.sync_reset_cloud_metadata(mark_all_dirty) {
            Ok(()) => true,
            Err(e) => {
                engine.set_error(e);
                false
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_page_info_json(
    engine: *mut NotatorEngine,
    page_id: *const c_char,
) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let Some(pid) = (unsafe { cstr_to_str(page_id) }) else {
            engine.set_error("invalid page_id");
            return ptr::null_mut();
        };
        match engine.get_page_info(pid) {
            Ok(Some(info)) => to_json_c(engine, Ok(info)),
            Ok(None) => {
                engine.set_error("page not found");
                ptr::null_mut()
            }
            Err(e) => {
                engine.set_error(e);
                ptr::null_mut()
            }
        }
    })
}

// ============================================================================
// 240Hz Ink Pipeline
// ============================================================================

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_set_brush(engine: *mut NotatorEngine, brush: NotatorBrushConfig) {
    guarded((), || {
        if let Some(engine) = unsafe { engine.as_mut() } {
            engine.set_brush(brush);
        }
    });
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_stroke_begin(
    engine: *mut NotatorEngine,
    sample: NotatorInputSample,
) -> NotatorStrokeUpdateResult {
    guarded(NotatorStrokeUpdateResult::default(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorStrokeUpdateResult::default();
        };
        engine.stroke_begin(sample)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_stroke_begin_at_zoom(
    engine: *mut NotatorEngine,
    sample: NotatorInputSample,
    zoom: f32,
) -> NotatorStrokeUpdateResult {
    guarded(NotatorStrokeUpdateResult::default(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorStrokeUpdateResult::default();
        };
        engine.stroke_begin_at_zoom(sample, zoom)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_stroke_append(
    engine: *mut NotatorEngine,
    samples: *const NotatorInputSample,
    count: usize,
) -> NotatorStrokeUpdateResult {
    guarded(NotatorStrokeUpdateResult::default(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorStrokeUpdateResult::default();
        };
        if samples.is_null() || count == 0 {
            return NotatorStrokeUpdateResult::default();
        }
        let slice = unsafe { std::slice::from_raw_parts(samples, count) };
        engine.stroke_append(slice)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_stroke_set_predicted(
    engine: *mut NotatorEngine,
    samples: *const NotatorInputSample,
    count: usize,
) -> NotatorStrokeUpdateResult {
    guarded(NotatorStrokeUpdateResult::default(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorStrokeUpdateResult::default();
        };
        let slice = if samples.is_null() || count == 0 {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(samples, count) }
        };
        engine.stroke_set_predicted(slice)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_update_estimated_sample(
    engine: *mut NotatorEngine,
    sample: NotatorInputSample,
) -> NotatorRect {
    guarded(NotatorRect::EMPTY, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorRect::EMPTY;
        };
        engine.update_estimated_sample(sample)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_update_estimated_samples(
    engine: *mut NotatorEngine,
    samples: *const NotatorInputSample,
    count: usize,
) -> NotatorEstimationUpdateResult {
    guarded(NotatorEstimationUpdateResult::default(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorEstimationUpdateResult::default();
        };
        if samples.is_null() || count == 0 {
            return NotatorEstimationUpdateResult::default();
        }
        let slice = unsafe { std::slice::from_raw_parts(samples, count) };
        engine.update_estimated_samples(slice)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_stroke_hold_snap(
    engine: *mut NotatorEngine,
) -> NotatorStrokeUpdateResult {
    guarded(NotatorStrokeUpdateResult::default(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorStrokeUpdateResult::default();
        };
        engine.stroke_hold_snap()
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_stroke_hold_snap_ex(
    engine: *mut NotatorEngine,
    snap_angles: bool,
    snap_to_grid: bool,
    grid_spacing_pt: f32,
) -> NotatorStrokeUpdateResult {
    guarded(NotatorStrokeUpdateResult::default(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorStrokeUpdateResult::default();
        };
        engine.stroke_hold_snap_ex(ShapeSnapOptions {
            snap_angles,
            snap_to_grid,
            grid_spacing_pt,
        })
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_stroke_end(
    engine: *mut NotatorEngine,
) -> NotatorStrokeUpdateResult {
    guarded(NotatorStrokeUpdateResult::default(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorStrokeUpdateResult::default();
        };
        engine.stroke_end()
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_stroke_cancel(engine: *mut NotatorEngine) -> NotatorRect {
    guarded(NotatorRect::EMPTY, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorRect::EMPTY;
        };
        engine.stroke_cancel()
    })
}

// ============================================================================
// Zero-Copy Vertex Buffers
// ============================================================================

fn write_slice_ptr<T>(slice: &[T], out_count: *mut usize) -> *const T {
    if !out_count.is_null() {
        unsafe {
            *out_count = slice.len();
        }
    }
    if slice.is_empty() {
        ptr::null()
    } else {
        slice.as_ptr()
    }
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_active_vertices(
    engine: *const NotatorEngine,
    out_count: *mut usize,
) -> *const NotatorInkVertex {
    guarded(ptr::null(), || {
        let Some(engine) = (unsafe { engine.as_ref() }) else {
            return write_slice_ptr(&[], out_count);
        };
        write_slice_ptr(engine.active_vertices(), out_count)
    })
}

/// # Safety
/// The engine and the writable revision pointer must be valid for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_active_vertex_prefix(
    engine: *const NotatorEngine,
    revision: *mut u64,
) -> usize {
    guarded(0, || {
        let (Some(engine), Some(revision)) = (unsafe { engine.as_ref() }, unsafe { revision.as_mut() }) else {
            return 0;
        };
        let (current, count) = engine.active_prefix(*revision);
        *revision = current;
        count
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_active_is_highlighter(engine: *const NotatorEngine) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_ref() }) else {
            return false;
        };
        engine.active_is_highlighter()
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_predicted_vertices(
    engine: *const NotatorEngine,
    out_count: *mut usize,
) -> *const NotatorInkVertex {
    guarded(ptr::null(), || {
        let Some(engine) = (unsafe { engine.as_ref() }) else {
            return write_slice_ptr(&[], out_count);
        };
        write_slice_ptr(engine.predicted_vertices(), out_count)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_scribble_highlight_vertices(
    engine: *const NotatorEngine,
    out_count: *mut usize,
) -> *const NotatorInkVertex {
    guarded(ptr::null(), || {
        let Some(engine) = (unsafe { engine.as_ref() }) else {
            return write_slice_ptr(&[], out_count);
        };
        write_slice_ptr(engine.scribble_highlight_vertices(), out_count)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_last_committed_stroke_vertices(
    engine: *const NotatorEngine,
    out_count: *mut usize,
) -> *const NotatorInkVertex {
    guarded(ptr::null(), || {
        let Some(engine) = (unsafe { engine.as_ref() }) else {
            return write_slice_ptr(&[], out_count);
        };
        write_slice_ptr(engine.last_committed_stroke_vertices(), out_count)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_last_committed_stroke_is_highlighter(
    engine: *const NotatorEngine,
) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_ref() }) else {
            return false;
        };
        engine.last_committed_stroke_is_highlighter()
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_query_rect_vertices(
    engine: *mut NotatorEngine,
    rect: NotatorRect,
    pass_kind: NotatorRenderPass,
    out_count: *mut usize,
) -> *const NotatorInkVertex {
    guarded(ptr::null(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return write_slice_ptr(&[], out_count);
        };
        let verts = engine.query_rect_vertices(rect, pass_kind);
        write_slice_ptr(verts, out_count)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_query_page_rect_vertices(
    engine: *mut NotatorEngine,
    page_id: *const c_char,
    rect: NotatorRect,
    pass_kind: NotatorRenderPass,
    out_count: *mut usize,
) -> *const NotatorInkVertex {
    guarded(ptr::null(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return write_slice_ptr(&[], out_count);
        };
        let Some(pid) = (unsafe { cstr_to_str(page_id) }) else {
            return write_slice_ptr(&[], out_count);
        };
        let verts = engine.query_page_rect_vertices(pid, rect, pass_kind);
        write_slice_ptr(verts, out_count)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_hover_hit_vertices(
    engine: *mut NotatorEngine,
    x: f32,
    y: f32,
    radius_pt: f32,
    out_count: *mut usize,
) -> *const NotatorInkVertex {
    guarded(ptr::null(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return write_slice_ptr(&[], out_count);
        };
        let verts = engine.hover_hit_vertices(x, y, radius_pt);
        write_slice_ptr(verts, out_count)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_page_thumbnail_vertices(
    engine: *mut NotatorEngine,
    page_id: *const c_char,
    pass_kind: NotatorRenderPass,
    out_count: *mut usize,
) -> *const NotatorInkVertex {
    guarded(ptr::null(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return write_slice_ptr(&[], out_count);
        };
        let Some(pid) = (unsafe { cstr_to_str(page_id) }) else {
            return write_slice_ptr(&[], out_count);
        };
        let verts = engine.page_thumbnail_vertices(pid, pass_kind);
        write_slice_ptr(verts, out_count)
    })
}

// ============================================================================
// Lasso Selection
// ============================================================================

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_lasso_outline_points(
    engine: *const NotatorEngine,
    out_count: *mut usize,
) -> *const NotatorPoint2D {
    guarded(ptr::null(), || {
        let Some(engine) = (unsafe { engine.as_ref() }) else {
            return write_slice_ptr(&[], out_count);
        };
        write_slice_ptr(engine.lasso_outline_points(), out_count)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_lasso_selected_count(engine: *const NotatorEngine) -> u32 {
    guarded(0, || {
        let Some(engine) = (unsafe { engine.as_ref() }) else {
            return 0;
        };
        engine.lasso_selected_count()
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_lasso_selected_bounds(
    engine: *const NotatorEngine,
) -> NotatorRect {
    guarded(NotatorRect::EMPTY, || {
        let Some(engine) = (unsafe { engine.as_ref() }) else {
            return NotatorRect::EMPTY;
        };
        engine.lasso_selected_bounds()
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_lasso_translate(
    engine: *mut NotatorEngine,
    dx: f32,
    dy: f32,
) -> NotatorRect {
    guarded(NotatorRect::EMPTY, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorRect::EMPTY;
        };
        engine.lasso_translate(dx, dy)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_lasso_transform(
    engine: *mut NotatorEngine,
    pivot_x: f32,
    pivot_y: f32,
    scale_x: f32,
    scale_y: f32,
    rotation_rad: f32,
    dx: f32,
    dy: f32,
) -> NotatorRect {
    guarded(NotatorRect::EMPTY, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorRect::EMPTY;
        };
        engine.lasso_transform(pivot_x, pivot_y, scale_x, scale_y, rotation_rad, dx, dy)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_lasso_recolor(
    engine: *mut NotatorEngine,
    r: f32,
    g: f32,
    b: f32,
    a: f32,
) -> NotatorRect {
    guarded(NotatorRect::EMPTY, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorRect::EMPTY;
        };
        engine.lasso_recolor(r, g, b, a)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_lasso_copy(engine: *mut NotatorEngine) -> u32 {
    guarded(0, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return 0;
        };
        engine.lasso_copy()
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_lasso_has_clipboard(engine: *const NotatorEngine) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_ref() }) else {
            return false;
        };
        engine.lasso_has_clipboard()
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_lasso_duplicate(
    engine: *mut NotatorEngine,
    offset_x: f32,
    offset_y: f32,
) -> NotatorRect {
    guarded(NotatorRect::EMPTY, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorRect::EMPTY;
        };
        engine.lasso_duplicate(offset_x, offset_y)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_lasso_paste(
    engine: *mut NotatorEngine,
    center_x: f32,
    center_y: f32,
) -> NotatorRect {
    guarded(NotatorRect::EMPTY, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorRect::EMPTY;
        };
        engine.lasso_paste(center_x, center_y)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_lasso_commit_transform(engine: *mut NotatorEngine) -> bool {
    guarded(false, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return false;
        };
        engine.lasso_commit_transform()
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_lasso_delete_selected(
    engine: *mut NotatorEngine,
) -> NotatorRect {
    guarded(NotatorRect::EMPTY, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorRect::EMPTY;
        };
        engine.lasso_delete_selected()
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_lasso_clear(engine: *mut NotatorEngine) {
    guarded((), || {
        if let Some(engine) = unsafe { engine.as_mut() } {
            engine.lasso_clear();
        }
    });
}

// ============================================================================
// Undo / Redo, Page Utilities & PDF Vector Export
// ============================================================================

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_can_undo(engine: *const NotatorEngine) -> bool {
    guarded(false, || {
        unsafe { engine.as_ref() }.is_some_and(NotatorEngine::can_undo)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_can_redo(engine: *const NotatorEngine) -> bool {
    guarded(false, || {
        unsafe { engine.as_ref() }.is_some_and(NotatorEngine::can_redo)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_undo(engine: *mut NotatorEngine) -> NotatorRect {
    guarded(NotatorRect::EMPTY, || {
        unsafe { engine.as_mut() }.map_or(NotatorRect::EMPTY, NotatorEngine::undo)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_redo(engine: *mut NotatorEngine) -> NotatorRect {
    guarded(NotatorRect::EMPTY, || {
        unsafe { engine.as_mut() }.map_or(NotatorRect::EMPTY, NotatorEngine::redo)
    })
}

/// # Safety
/// Non-null pointers must be valid for the call; page_id must be NUL-terminated.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_page_insert_space(
    engine: *mut NotatorEngine,
    page_id: *const c_char,
    y: f32,
    dy: f32,
    page_height: f32,
) -> NotatorRect {
    guarded(NotatorRect::EMPTY, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorRect::EMPTY;
        };
        let Some(page_id) = (unsafe { cstr_to_str(page_id) }) else {
            return NotatorRect::EMPTY;
        };
        match engine.insert_space(page_id, y, dy, page_height) {
            Ok(rect) => rect,
            Err(message) => {
                engine.set_error(message.to_owned());
                NotatorRect::EMPTY
            }
        }
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_page_clear(engine: *mut NotatorEngine) -> NotatorRect {
    guarded(NotatorRect::EMPTY, || {
        unsafe { engine.as_mut() }.map_or(NotatorRect::EMPTY, NotatorEngine::page_clear)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_page_stroke_count(engine: *const NotatorEngine) -> u32 {
    guarded(0, || {
        unsafe { engine.as_ref() }.map_or(0, NotatorEngine::page_stroke_count)
    })
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_page_encoded_byte_size(engine: *const NotatorEngine) -> u64 {
    guarded(0, || {
        unsafe { engine.as_ref() }.map_or(0, NotatorEngine::page_encoded_byte_size)
    })
}

/// # Safety
/// Buffers must be valid for their declared lengths for the duration of the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_add_agent_ink(
    engine: *mut NotatorEngine,
    page_id: *const c_char,
    size: NotatorPoint2D,
    points: *const NotatorPoint2D,
    count: usize,
    lengths: *const u32,
    paths: usize,
) -> NotatorRect {
    guarded(NotatorRect::EMPTY, || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return NotatorRect::EMPTY;
        };
        let Some(id) = (unsafe { cstr_to_str(page_id) }) else {
            return NotatorRect::EMPTY;
        };
        if points.is_null()
            || lengths.is_null()
            || !(2..=1024).contains(&count)
            || !(1..=32).contains(&paths)
        {
            return NotatorRect::EMPTY;
        }
        let dirty = engine.add_agent_ink(
            id,
            size,
            unsafe { std::slice::from_raw_parts(points, count) },
            unsafe { std::slice::from_raw_parts(lengths, paths) },
        );
        if dirty.is_empty() {
            engine.set_error("Invalid drawing or page busy");
        }
        dirty
    })
}

pub struct NotatorSnapshot(Vec<crate::codec::SnapshotStroke>);

/// # Safety
/// Pass a live engine and a null-terminated page ID.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_snapshot_new(
    engine: *mut NotatorEngine,
    page_id: *const c_char,
) -> *mut NotatorSnapshot {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let id = unsafe { cstr_to_str(page_id) };
        match id.and_then(|id| engine.share_snapshot(id)) {
            Some(strokes) => Box::into_raw(Box::new(NotatorSnapshot(strokes))),
            None => {
                engine.set_error("Finish editing the current page before sharing.");
                ptr::null_mut()
            }
        }
    })
}

/// # Safety
/// The snapshot must remain live through all calls. The visitor must not retain
/// the borrowed point or color buffers after returning.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_snapshot_draw(
    snapshot: *const NotatorSnapshot,
    context: *mut std::ffi::c_void,
    visit: Option<
        extern "C" fn(*mut std::ffi::c_void, *const f32, bool, *const NotatorPoint2D, usize, f32),
    >,
) -> bool {
    guarded(false, || {
        let (Some(snapshot), Some(visit)) = (unsafe { snapshot.as_ref() }, visit) else {
            return false;
        };
        if context.is_null() {
            return false;
        }
        let mut path = Vec::new();
        for marker in [true, false] {
            for stroke in &snapshot.0 {
                if stroke.style.tool.is_highlighter() != marker || stroke.points.is_empty() {
                    continue;
                }
                path.clear();
                path.extend(
                    stroke
                        .points
                        .iter()
                        .map(|p| NotatorPoint2D { x: p.x, y: p.y }),
                );
                visit(
                    context,
                    stroke.style.color.as_ptr(),
                    marker,
                    path.as_ptr(),
                    path.len(),
                    stroke.style.width_pt,
                );
            }
        }
        true
    })
}

/// # Safety
/// Pass a snapshot created by notator_snapshot_new exactly once, after drawing.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_snapshot_free(snapshot: *mut NotatorSnapshot) {
    guarded((), || {
        if !snapshot.is_null() {
            unsafe { drop(Box::from_raw(snapshot)) };
        }
    });
}

/// # Safety
/// All non-null pointer arguments must be valid for the duration of this FFI call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn notator_page_export_strokes_json(
    engine: *mut NotatorEngine,
    page_id: *const c_char,
) -> *mut c_char {
    guarded(ptr::null_mut(), || {
        let Some(engine) = (unsafe { engine.as_mut() }) else {
            return ptr::null_mut();
        };
        let Some(pid) = (unsafe { cstr_to_str(page_id) }) else {
            engine.set_error("invalid page_id");
            return ptr::null_mut();
        };
        match engine.export_page_strokes_json(pid) {
            Ok(json) => string_to_c(json),
            Err(e) => {
                engine.set_error(e);
                ptr::null_mut()
            }
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::{NotatorShapeKind, NotatorToolKind};

    #[test]
    fn c_ffi_smoke_test_full_lifecycle() {
        unsafe {
            // Null safety check
            assert!(notator_engine_new(ptr::null()).is_null());
            assert!(!notator_can_undo(ptr::null()));
            assert_eq!(notator_page_stroke_count(ptr::null()), 0);

            let mem = CString::new(":memory:").unwrap();
            let engine = notator_engine_new(mem.as_ptr());
            assert!(!engine.is_null());

            let title = CString::new("FFI Note").unwrap();
            let nb_json_ptr = notator_notebook_create(
                engine,
                title.as_ptr(),
                ptr::null(),
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Dotted5mm,
            );
            assert!(!nb_json_ptr.is_null());
            let nb_json = CStr::from_ptr(nb_json_ptr).to_str().unwrap().to_string();
            notator_string_free(nb_json_ptr);

            let parsed: serde_json::Value = serde_json::from_str(&nb_json).unwrap();
            let page_id = CString::new(parsed["first_page_id"].as_str().unwrap()).unwrap();
            assert!(notator_page_open(engine, page_id.as_ptr()));

            notator_set_brush(
                engine,
                NotatorBrushConfig {
                    tool: NotatorToolKind::FountainPen,
                    width_pt: 2.4,
                    ..Default::default()
                },
            );

            let s0 = NotatorInputSample {
                x: 20.0,
                y: 30.0,
                timestamp: 0.0,
                force: 0.4,
                estimation_id: 77,
                ..Default::default()
            };
            let begin_res = notator_stroke_begin(engine, s0);
            assert!(begin_res.active_vertex_count > 0);

            let batch = [
                NotatorInputSample {
                    x: 50.0,
                    y: 31.0,
                    timestamp: 0.01,
                    force: 0.7,
                    estimation_id: 78,
                    ..Default::default()
                },
                NotatorInputSample {
                    x: 85.0,
                    y: 31.5,
                    timestamp: 0.02,
                    force: 0.75,
                    estimation_id: 79,
                    ..Default::default()
                },
                NotatorInputSample {
                    x: 120.0,
                    y: 31.0,
                    timestamp: 0.03,
                    force: 0.8,
                    estimation_id: 80,
                    ..Default::default()
                },
            ];
            let append_res = notator_stroke_append(engine, batch.as_ptr(), batch.len());
            assert!(append_res.active_vertex_count > 0);

            // Ephemeral prediction
            let pred = [NotatorInputSample {
                x: 140.0,
                y: 31.0,
                timestamp: 0.025,
                force: 0.8,
                is_predicted: 1,
                ..Default::default()
            }];
            let pred_res = notator_stroke_set_predicted(engine, pred.as_ptr(), pred.len());
            assert!(pred_res.predicted_vertex_count > 0);

            let mut pred_len = 0usize;
            let pred_ptr = notator_predicted_vertices(engine, &mut pred_len);
            assert!(!pred_ptr.is_null() && pred_len == pred_res.predicted_vertex_count as usize);

            // Late estimation patch (both single-sample compat and batched C ABI)
            let patch_rect = notator_update_estimated_sample(
                engine,
                NotatorInputSample {
                    force: 1.0,
                    altitude: 0.5,
                    estimation_id: 78,
                    ..Default::default()
                },
            );
            assert!(!patch_rect.is_empty());

            let batch_patches = [
                NotatorInputSample {
                    force: 0.9,
                    altitude: 0.6,
                    estimation_id: 79,
                    ..Default::default()
                },
                NotatorInputSample {
                    force: 0.95,
                    altitude: 0.55,
                    estimation_id: 80,
                    ..Default::default()
                },
            ];
            let batch_res = notator_update_estimated_samples(
                engine,
                batch_patches.as_ptr(),
                batch_patches.len(),
            );
            assert_eq!(batch_res.active_changed, 1);
            assert_eq!(batch_res.committed_changed, 0);
            assert!(!batch_res.dirty_rect.is_empty());

            // Hold-to-snap line
            let snap_res = notator_stroke_hold_snap(engine);
            assert_eq!(snap_res.snapped_shape, NotatorShapeKind::Line);

            // End stroke -> commits
            let end_res = notator_stroke_end(engine);
            assert_eq!(end_res.committed_changed, 1);
            assert_eq!(notator_page_stroke_count(engine), 1);

            // Fast single-stroke tile stamp accessor
            let mut last_len = 0usize;
            let last_ptr = notator_last_committed_stroke_vertices(engine, &mut last_len);
            assert!(!last_ptr.is_null() && last_len > 0 && last_len.is_multiple_of(3));
            assert!(!notator_last_committed_stroke_is_highlighter(engine));

            // Tile query
            let mut tile_len = 0usize;
            let tile_ptr = notator_query_rect_vertices(
                engine,
                NotatorRect::new(0.0, 0.0, 512.0, 512.0),
                NotatorRenderPass::Ink,
                &mut tile_len,
            );
            assert!(!tile_ptr.is_null() && tile_len > 0 && tile_len.is_multiple_of(3));

            // Thumbnail query & PDF export
            let mut thumb_len = 0usize;
            let thumb_ptr = notator_page_thumbnail_vertices(
                engine,
                page_id.as_ptr(),
                NotatorRenderPass::All,
                &mut thumb_len,
            );
            assert!(!thumb_ptr.is_null() && thumb_len == tile_len);

            assert!(notator_page_save(engine));
            assert!(notator_page_encoded_byte_size(engine) > 0);

            let exp_ptr = notator_page_export_strokes_json(engine, page_id.as_ptr());
            assert!(!exp_ptr.is_null());
            let exp_str = CStr::from_ptr(exp_ptr).to_str().unwrap();
            assert!(exp_str.contains("\"strokes\":[{"));
            notator_string_free(exp_ptr);

            let wrong = CString::new("different").unwrap();
            assert!(notator_snapshot_new(engine, wrong.as_ptr()).is_null());
            let snapshot = notator_snapshot_new(engine, page_id.as_ptr());
            assert!(!snapshot.is_null());
            notator_page_clear(engine);
            notator_engine_free(engine);

            extern "C" fn count_path(
                ctx: *mut std::ffi::c_void,
                _: *const f32,
                _: bool,
                _: *const NotatorPoint2D,
                count: usize,
                _: f32,
            ) {
                if count > 0 {
                    unsafe { *ctx.cast::<usize>() += 1 };
                }
            }
            let mut paths = 0usize;
            let ctx = ptr::addr_of_mut!(paths).cast();
            assert!(!notator_snapshot_draw(snapshot, ctx, None));
            assert!(notator_snapshot_draw(snapshot, ctx, Some(count_path)));
            assert_eq!(paths, 1);
            notator_snapshot_free(snapshot);
        }
    }

    #[test]
    fn c_ffi_notebook_create_with_size_preserves_dimensions() {
        unsafe {
            let mem = CString::new(":memory:").unwrap();
            let engine = notator_engine_new(mem.as_ptr());
            assert!(!engine.is_null());

            let title = CString::new("A4 Landscape").unwrap();
            let nb_ptr = notator_notebook_create_with_size(
                engine,
                title.as_ptr(),
                ptr::null(),
                NotatorPaperSurface::Sepia,
                NotatorPaperTemplate::Grid5mm,
                841.89,
                595.28,
            );
            assert!(!nb_ptr.is_null());
            let nb_json = CStr::from_ptr(nb_ptr).to_str().unwrap().to_string();
            notator_string_free(nb_ptr);

            let parsed: serde_json::Value = serde_json::from_str(&nb_json).unwrap();
            assert!((parsed["first_page_width_pt"].as_f64().unwrap() - 841.89).abs() < 0.05);
            assert!((parsed["first_page_height_pt"].as_f64().unwrap() - 595.28).abs() < 0.05);

            // Verify list_notebooks returns matching first_page_width_pt / first_page_height_pt
            let list_ptr = notator_notebook_list_json(
                engine,
                ptr::null(),
                ptr::null(),
                false,
                ptr::null(),
            );
            assert!(!list_ptr.is_null());
            let list_json = CStr::from_ptr(list_ptr).to_str().unwrap().to_string();
            notator_string_free(list_ptr);

            let listed: serde_json::Value = serde_json::from_str(&list_json).unwrap();
            assert_eq!(listed.as_array().unwrap().len(), 1);
            assert!((listed[0]["first_page_width_pt"].as_f64().unwrap() - 841.89).abs() < 0.05);
            assert!((listed[0]["first_page_height_pt"].as_f64().unwrap() - 595.28).abs() < 0.05);

            // Verify duplicate preserves landscape dimensions too
            let nb_id = CString::new(parsed["id"].as_str().unwrap()).unwrap();
            let dup_ptr = notator_notebook_duplicate(engine, nb_id.as_ptr());
            assert!(!dup_ptr.is_null());
            let dup_json = CStr::from_ptr(dup_ptr).to_str().unwrap().to_string();
            notator_string_free(dup_ptr);

            let dup: serde_json::Value = serde_json::from_str(&dup_json).unwrap();
            assert!((dup["first_page_width_pt"].as_f64().unwrap() - 841.89).abs() < 0.05);
            assert!((dup["first_page_height_pt"].as_f64().unwrap() - 595.28).abs() < 0.05);

            notator_engine_free(engine);
        }
    }

    #[test]
    fn c_ffi_wave1_multipage_lasso_pdf_and_snap_ex_roundtrip() {
        unsafe {
            // Null safety checks for all new C ABI exports
            assert!(!notator_lasso_has_clipboard(ptr::null()));
            assert_eq!(notator_lasso_copy(ptr::null_mut()), 0);
            assert!(notator_page_add_with_pdf(
                ptr::null_mut(),
                ptr::null(),
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
                612.0,
                792.0,
                ptr::null(),
                -1
            )
            .is_null());
            assert!(!notator_page_set_pdf_background(
                ptr::null_mut(),
                ptr::null(),
                ptr::null(),
                -1
            ));
            let mut null_cnt = 99usize;
            assert!(notator_query_page_rect_vertices(
                ptr::null_mut(),
                ptr::null(),
                NotatorRect::new(0.0, 0.0, 100.0, 100.0),
                NotatorRenderPass::All,
                &mut null_cnt
            )
            .is_null());
            assert_eq!(null_cnt, 0);

            let mem = CString::new(":memory:").unwrap();
            let engine = notator_engine_new(mem.as_ptr());
            assert!(!engine.is_null());

            let title = CString::new("Wave1").unwrap();
            let nb_ptr = notator_notebook_create(
                engine,
                title.as_ptr(),
                ptr::null(),
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Grid5mm,
            );
            let nb_json = CStr::from_ptr(nb_ptr).to_str().unwrap().to_string();
            notator_string_free(nb_ptr);
            let nb_val: serde_json::Value = serde_json::from_str(&nb_json).unwrap();
            let nb_id = CString::new(nb_val["id"].as_str().unwrap()).unwrap();
            let p0_id = CString::new(nb_val["first_page_id"].as_str().unwrap()).unwrap();

            // 1. Add PDF-backed page via C ABI
            let asset_id = CString::new("pdf_asset_99").unwrap();
            let p1_ptr = notator_page_add_with_pdf(
                engine,
                nb_id.as_ptr(),
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
                612.0,
                792.0,
                asset_id.as_ptr(),
                4,
            );
            assert!(!p1_ptr.is_null());
            let p1_json = CStr::from_ptr(p1_ptr).to_str().unwrap().to_string();
            notator_string_free(p1_ptr);
            let p1_val: serde_json::Value = serde_json::from_str(&p1_json).unwrap();
            assert_eq!(p1_val["pdf_asset_id"].as_str(), Some("pdf_asset_99"));
            assert_eq!(p1_val["pdf_page_index"].as_i64(), Some(4));
            let p1_id = CString::new(p1_val["id"].as_str().unwrap()).unwrap();

            // Clear and re-set PDF background on page 0
            assert!(notator_page_set_pdf_background(
                engine,
                p0_id.as_ptr(),
                asset_id.as_ptr(),
                0
            ));
            assert!(notator_page_set_pdf_background(
                engine,
                p0_id.as_ptr(),
                ptr::null(),
                -1
            ));

            // 2. Open page 0, draw a line, snap with notator_stroke_hold_snap_ex
            assert!(notator_page_open(engine, p0_id.as_ptr()));
            notator_set_brush(
                engine,
                NotatorBrushConfig {
                    tool: NotatorToolKind::Monoline,
                    width_pt: 2.5,
                    hold_to_snap_enabled: 1,
                    ..Default::default()
                },
            );
            notator_stroke_begin(
                engine,
                NotatorInputSample {
                    x: 21.0,
                    y: 41.0,
                    timestamp: 0.0,
                    ..Default::default()
                },
            );
            let pts = [
                NotatorInputSample {
                    x: 60.0,
                    y: 42.0,
                    timestamp: 0.01,
                    ..Default::default()
                },
                NotatorInputSample {
                    x: 100.0,
                    y: 43.0,
                    timestamp: 0.02,
                    ..Default::default()
                },
                NotatorInputSample {
                    x: 141.0,
                    y: 44.0,
                    timestamp: 0.03,
                    ..Default::default()
                },
            ];
            notator_stroke_append(engine, pts.as_ptr(), pts.len());
            let snap_res = notator_stroke_hold_snap_ex(engine, true, true, 20.0);
            assert_eq!(snap_res.snapped_shape, NotatorShapeKind::Line);
            notator_stroke_end(engine);
            assert_eq!(notator_page_stroke_count(engine), 1);

            // 3. Lasso select -> transform -> commit -> recolor -> copy -> duplicate
            notator_set_brush(
                engine,
                NotatorBrushConfig {
                    tool: NotatorToolKind::Lasso,
                    ..Default::default()
                },
            );
            notator_stroke_begin(
                engine,
                NotatorInputSample {
                    x: 0.0,
                    y: 0.0,
                    timestamp: 0.1,
                    ..Default::default()
                },
            );
            let box_pts = [
                NotatorInputSample { x: 200.0, y: 0.0, timestamp: 0.11, ..Default::default() },
                NotatorInputSample { x: 200.0, y: 100.0, timestamp: 0.12, ..Default::default() },
                NotatorInputSample { x: 0.0, y: 100.0, timestamp: 0.13, ..Default::default() },
            ];
            notator_stroke_append(engine, box_pts.as_ptr(), box_pts.len());
            notator_stroke_end(engine);
            assert_eq!(notator_lasso_selected_count(engine), 1);

            assert!(!notator_lasso_transform(engine, 80.0, 40.0, 1.5, 1.5, 0.25, 10.0, 15.0).is_empty());
            assert!(notator_lasso_commit_transform(engine));
            assert!(!notator_lasso_recolor(engine, 0.2, 0.4, 0.9, 1.0).is_empty());
            assert_eq!(notator_lasso_copy(engine), 1);
            assert!(notator_lasso_has_clipboard(engine));
            assert!(!notator_lasso_duplicate(engine, 20.0, 20.0).is_empty());
            assert_eq!(notator_page_stroke_count(engine), 2);

            // 4. Switch to page 1, paste from clipboard, and query neighbor page 0 vertices!
            assert!(notator_page_open(engine, p1_id.as_ptr()));
            assert!(notator_lasso_has_clipboard(engine));
            assert!(!notator_lasso_paste(engine, 250.0, 300.0).is_empty());
            assert_eq!(notator_page_stroke_count(engine), 1);

            let mut p0_vert_count = 0usize;
            let p0_verts = notator_query_page_rect_vertices(
                engine,
                p0_id.as_ptr(),
                NotatorRect::new(0.0, 0.0, 612.0, 792.0),
                NotatorRenderPass::Ink,
                &mut p0_vert_count,
            );
            assert!(!p0_verts.is_null() && p0_vert_count > 0 && p0_vert_count.is_multiple_of(3));

            // Verify PDF export JSON on page 1 preserves pdf_asset_id & pdf_page_index
            let exp_ptr = notator_page_export_strokes_json(engine, p1_id.as_ptr());
            assert!(!exp_ptr.is_null());
            let exp_json = CStr::from_ptr(exp_ptr).to_str().unwrap().to_string();
            notator_string_free(exp_ptr);
            let exp_val: serde_json::Value = serde_json::from_str(&exp_json).unwrap();
            assert_eq!(exp_val["pdf_asset_id"].as_str(), Some("pdf_asset_99"));
            assert_eq!(exp_val["pdf_page_index"].as_i64(), Some(4));

            notator_engine_free(engine);
        }
    }

    #[test]
    fn c_ffi_file_backed_async_save_flush_barrier_and_reopen() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        let dir = std::env::temp_dir().join(format!(
            "notator_ffi_autosave_{}_{nanos}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let db_path = dir.join("ffi_autosave.sqlite");
        let c_db_path = CString::new(db_path.to_str().unwrap()).unwrap();

        unsafe {
            // Null safety checks for new async/flush exports.
            assert!(!notator_page_save_async(ptr::null_mut()));
            assert!(!notator_saves_flush(ptr::null_mut()));
            assert!(!notator_saves_has_pending(ptr::null()));
            assert!(notator_saves_last_error(ptr::null()).is_null());

            let engine = notator_engine_new(c_db_path.as_ptr());
            assert!(!engine.is_null());

            let title = CString::new("FFI Autosave").unwrap();
            let nb_ptr = notator_notebook_create(
                engine,
                title.as_ptr(),
                ptr::null(),
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Dotted5mm,
            );
            let nb_json = CStr::from_ptr(nb_ptr).to_str().unwrap().to_string();
            notator_string_free(nb_ptr);
            let nb_val: serde_json::Value = serde_json::from_str(&nb_json).unwrap();
            let nb_id = CString::new(nb_val["id"].as_str().unwrap()).unwrap();
            let p0_id = CString::new(nb_val["first_page_id"].as_str().unwrap()).unwrap();

            let p1_ptr = notator_page_add(
                engine,
                nb_id.as_ptr(),
                NotatorPaperSurface::WarmAlabaster,
                NotatorPaperTemplate::Dotted5mm,
                612.0,
                792.0,
            );
            let p1_json = CStr::from_ptr(p1_ptr).to_str().unwrap().to_string();
            notator_string_free(p1_ptr);
            let p1_val: serde_json::Value = serde_json::from_str(&p1_json).unwrap();
            let p1_id = CString::new(p1_val["id"].as_str().unwrap()).unwrap();

            assert!(notator_page_open(engine, p0_id.as_ptr()));
            notator_set_brush(
                engine,
                NotatorBrushConfig {
                    tool: NotatorToolKind::FountainPen,
                    width_pt: 2.2,
                    ..Default::default()
                },
            );

            for i in 0..3 {
                let y = 30.0 + i as f32 * 25.0;
                notator_stroke_begin(
                    engine,
                    NotatorInputSample {
                        x: 20.0,
                        y,
                        timestamp: i as f64 * 0.1,
                        force: 0.6,
                        ..Default::default()
                    },
                );
                let tail = [NotatorInputSample {
                    x: 150.0,
                    y: y + 4.0,
                    timestamp: i as f64 * 0.1 + 0.02,
                    force: 0.6,
                    ..Default::default()
                }];
                notator_stroke_append(engine, tail.as_ptr(), tail.len());
                notator_stroke_end(engine);
                assert!(notator_page_save_async(engine));
            }

            // Switch to page 1 (non-blocking handoff) and draw 2 strokes.
            assert!(notator_page_open(engine, p1_id.as_ptr()));
            for i in 0..2 {
                let y = 50.0 + i as f32 * 30.0;
                notator_stroke_begin(
                    engine,
                    NotatorInputSample {
                        x: 40.0,
                        y,
                        timestamp: 1.0 + i as f64 * 0.1,
                        force: 0.5,
                        ..Default::default()
                    },
                );
                let tail = [NotatorInputSample {
                    x: 180.0,
                    y,
                    timestamp: 1.0 + i as f64 * 0.1 + 0.02,
                    force: 0.5,
                    ..Default::default()
                }];
                notator_stroke_append(engine, tail.as_ptr(), tail.len());
                notator_stroke_end(engine);
            }

            assert!(notator_saves_flush(engine));
            assert!(!notator_saves_has_pending(engine));
            assert!(notator_saves_last_error(engine).is_null());
            notator_engine_free(engine);

            // Reopen the SQLite file in a new engine and verify both pages persisted.
            let reopened = notator_engine_new(c_db_path.as_ptr());
            assert!(!reopened.is_null());
            assert!(notator_page_open(reopened, p0_id.as_ptr()));
            assert_eq!(notator_page_stroke_count(reopened), 3);
            assert!(notator_page_open(reopened, p1_id.as_ptr()));
            assert_eq!(notator_page_stroke_count(reopened), 2);
            notator_engine_free(reopened);
        }

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn ffi_checkpoint_referenced_pdfs_and_cross_engine_page_reload() {
        let dir = std::env::temp_dir().join(format!(
            "notator_ffi_durability_{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        let _ = std::fs::create_dir_all(&dir);
        let db_path = dir.join("durability.sqlite");
        let c_db_path = CString::new(db_path.to_str().unwrap()).unwrap();

        unsafe {
            assert!(!notator_storage_checkpoint(ptr::null_mut()));
            assert!(notator_pdf_referenced_assets_json(ptr::null_mut()).is_null());
            assert!(!notator_page_reload(ptr::null_mut(), ptr::null()));

            let eng_a = notator_engine_new(c_db_path.as_ptr());
            let eng_b = notator_engine_new(c_db_path.as_ptr());
            assert!(!eng_a.is_null() && !eng_b.is_null());

            let title = CString::new("Shared Note").unwrap();
            let nb_ptr = notator_notebook_create(
                eng_a,
                title.as_ptr(),
                ptr::null(),
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
            );
            let nb_json = CStr::from_ptr(nb_ptr).to_str().unwrap().to_string();
            notator_string_free(nb_ptr);
            let nb_val: serde_json::Value = serde_json::from_str(&nb_json).unwrap();
            let p0_id = CString::new(nb_val["first_page_id"].as_str().unwrap()).unwrap();
            let asset_id = CString::new("pdf_shared_1").unwrap();
            assert!(notator_page_set_pdf_background(
                eng_a,
                p0_id.as_ptr(),
                asset_id.as_ptr(),
                0
            ));

            let refs_ptr = notator_pdf_referenced_assets_json(eng_a);
            assert!(!refs_ptr.is_null());
            let refs_json = CStr::from_ptr(refs_ptr).to_str().unwrap().to_string();
            notator_string_free(refs_ptr);
            let refs: Vec<String> = serde_json::from_str(&refs_json).unwrap();
            assert_eq!(refs, vec!["pdf_shared_1".to_string()]);

            // Open page in both engines, draw in eng_a, flush + checkpoint, then reload in eng_b.
            assert!(notator_page_open(eng_a, p0_id.as_ptr()));
            assert!(notator_page_open(eng_b, p0_id.as_ptr()));
            assert_eq!(notator_page_stroke_count(eng_b), 0);

            notator_stroke_begin(
                eng_a,
                NotatorInputSample {
                    x: 20.0,
                    y: 20.0,
                    timestamp: 0.0,
                    force: 0.5,
                    ..Default::default()
                },
            );
            let tail = [NotatorInputSample {
                x: 120.0,
                y: 25.0,
                timestamp: 0.02,
                force: 0.5,
                ..Default::default()
            }];
            notator_stroke_append(eng_a, tail.as_ptr(), tail.len());
            notator_stroke_end(eng_a);
            assert!(notator_storage_checkpoint(eng_a));

            assert!(notator_page_reload(eng_b, p0_id.as_ptr()));
            assert_eq!(notator_page_stroke_count(eng_b), 1);

            // Regression (#8): dirty unsaved in-memory page in eng_b must NOT be overwritten by reload.
            notator_stroke_begin(
                eng_b,
                NotatorInputSample {
                    x: 40.0,
                    y: 60.0,
                    timestamp: 0.0,
                    force: 0.5,
                    ..Default::default()
                },
            );
            let tail_b = [NotatorInputSample {
                x: 90.0,
                y: 65.0,
                timestamp: 0.02,
                force: 0.5,
                ..Default::default()
            }];
            notator_stroke_append(eng_b, tail_b.as_ptr(), tail_b.len());
            notator_stroke_end(eng_b);
            assert_eq!(notator_page_stroke_count(eng_b), 2);
            assert!(!notator_page_reload(eng_b, p0_id.as_ptr()));
            assert_eq!(notator_page_stroke_count(eng_b), 2);

            // Regression (#18): null byte buffer pointer with non-zero length must be rejected.
            let key = CString::new("test_key").unwrap();
            assert!(!notator_sync_set_state(eng_a, key.as_ptr(), ptr::null(), 16));
            let nb_id_c = CString::new(nb_val["id"].as_str().unwrap()).unwrap();
            assert!(!notator_scratch_sheet_upsert(
                eng_a,
                nb_id_c.as_ptr(),
                300.0,
                400.0,
                ptr::null(),
                8
            ));
            let rtype = CString::new("Notebook").unwrap();
            assert!(!notator_sync_mark_pushed(
                eng_a,
                rtype.as_ptr(),
                nb_id_c.as_ptr(),
                1,
                ptr::null(),
                ptr::null(),
                4
            ));
            let empty_batch = CString::new("[]").unwrap();
            let bad_slice = [NotatorBlobSlice {
                ptr: ptr::null(),
                len: 12,
            }];
            assert!(
                notator_sync_apply_remote_batch_json(
                    eng_a,
                    empty_batch.as_ptr(),
                    bad_slice.as_ptr(),
                    1
                )
                .is_null()
            );

            // Regression (#8 round 2): two engines editing the same page independently must
            // preserve BOTH strokes via a Zero-Loss Conflict Copy instead of silently overwriting.
            // eng_a draws a concurrent stroke and flushes first; eng_b then flushes its independent stroke.
            notator_stroke_begin(
                eng_a,
                NotatorInputSample {
                    x: 150.0,
                    y: 120.0,
                    timestamp: 0.1,
                    force: 0.5,
                    ..Default::default()
                },
            );
            let tail_a2 = [NotatorInputSample {
                x: 210.0,
                y: 125.0,
                timestamp: 0.12,
                force: 0.5,
                ..Default::default()
            }];
            notator_stroke_append(eng_a, tail_a2.as_ptr(), tail_a2.len());
            notator_stroke_end(eng_a);
            assert!(notator_saves_flush(eng_a));

            assert!(notator_saves_flush(eng_b));
            // Follow-up saves from eng_b must update the SAME conflict copy in-place (never multiplying pages).
            for step in 0..2 {
                let x = 30.0 + (step as f32) * 20.0;
                notator_stroke_begin(
                    eng_b,
                    NotatorInputSample {
                        x,
                        y: 180.0,
                        timestamp: 0.2 + (step as f64) * 0.05,
                        force: 0.5,
                        ..Default::default()
                    },
                );
                let t = [NotatorInputSample {
                    x: x + 15.0,
                    y: 185.0,
                    timestamp: 0.22 + (step as f64) * 0.05,
                    force: 0.5,
                    ..Default::default()
                }];
                notator_stroke_append(eng_b, t.as_ptr(), t.len());
                notator_stroke_end(eng_b);
                assert!(notator_saves_flush(eng_b));
            }
            let nb_detail_ptr = notator_notebook_get_json(eng_a, nb_id_c.as_ptr());
            assert!(!nb_detail_ptr.is_null());
            let nb_detail_json = CStr::from_ptr(nb_detail_ptr).to_str().unwrap().to_string();
            notator_string_free(nb_detail_ptr);
            let nb_detail: serde_json::Value = serde_json::from_str(&nb_detail_json).unwrap();
            let pages = nb_detail["pages"].as_array().unwrap();
            assert_eq!(pages.len(), 2, "concurrent sibling edits must create exactly 1 conflict copy page");

            // Regression (round-3 P1): metadata edit (right margin) + 3 saves in eng_a must NEVER trigger conflict copies!
            assert!(notator_page_extend_right_margin(eng_a, p0_id.as_ptr(), 120.0));
            for step in 0..3 {
                let x = 200.0 + (step as f32) * 15.0;
                notator_stroke_begin(
                    eng_a,
                    NotatorInputSample {
                        x,
                        y: 220.0,
                        timestamp: 0.5 + (step as f64) * 0.05,
                        force: 0.5,
                        ..Default::default()
                    },
                );
                let t = [NotatorInputSample {
                    x: x + 10.0,
                    y: 225.0,
                    timestamp: 0.52 + (step as f64) * 0.05,
                    force: 0.5,
                    ..Default::default()
                }];
                notator_stroke_append(eng_a, t.as_ptr(), t.len());
                notator_stroke_end(eng_a);
                assert!(notator_saves_flush(eng_a));
            }
            let nb_detail_ptr2 = notator_notebook_get_json(eng_a, nb_id_c.as_ptr());
            let nb_detail_json2 = CStr::from_ptr(nb_detail_ptr2).to_str().unwrap().to_string();
            notator_string_free(nb_detail_ptr2);
            let nb_detail2: serde_json::Value = serde_json::from_str(&nb_detail_json2).unwrap();
            assert_eq!(
                nb_detail2["pages"].as_array().unwrap().len(),
                2,
                "single-window right-margin edit + 3 saves must not create spurious conflict copies"
            );

            // Regression (round-3 P1): preloaded neighbor page must preserve base hash and detect sibling conflict!
            let p2_ptr = notator_page_add(
                eng_a,
                nb_id_c.as_ptr(),
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
                612.0,
                792.0,
            );
            let p2_json = CStr::from_ptr(p2_ptr).to_str().unwrap().to_string();
            notator_string_free(p2_ptr);
            let p2_val: serde_json::Value = serde_json::from_str(&p2_json).unwrap();
            let p2_id = CString::new(p2_val["id"].as_str().unwrap()).unwrap();
            // Preload p2 into eng_b's neighbor cache via query_page_rect_vertices while p0 is active.
            let mut vcount: usize = 0;
            let _ = notator_query_page_rect_vertices(
                eng_b,
                p2_id.as_ptr(),
                NotatorRect::new(0.0, 0.0, 612.0, 792.0),
                NotatorRenderPass::Ink,
                &mut vcount,
            );
            // eng_a opens p2, draws, and flushes.
            assert!(notator_page_open(eng_a, p2_id.as_ptr()));
            notator_stroke_begin(
                eng_a,
                NotatorInputSample { x: 10.0, y: 10.0, timestamp: 1.0, force: 0.5, ..Default::default() },
            );
            let ta = [NotatorInputSample { x: 60.0, y: 15.0, timestamp: 1.02, force: 0.5, ..Default::default() }];
            notator_stroke_append(eng_a, ta.as_ptr(), ta.len());
            notator_stroke_end(eng_a);
            assert!(notator_saves_flush(eng_a));

            // eng_b opens preloaded p2 from neighbor cache, draws different ink, and flushes -> must create conflict copy!
            assert!(notator_page_open(eng_b, p2_id.as_ptr()));
            notator_stroke_begin(
                eng_b,
                NotatorInputSample { x: 100.0, y: 100.0, timestamp: 1.1, force: 0.5, ..Default::default() },
            );
            let tb = [NotatorInputSample { x: 160.0, y: 105.0, timestamp: 1.12, force: 0.5, ..Default::default() }];
            notator_stroke_append(eng_b, tb.as_ptr(), tb.len());
            notator_stroke_end(eng_b);
            assert!(notator_saves_flush(eng_b));

            let nb_detail_ptr3 = notator_notebook_get_json(eng_a, nb_id_c.as_ptr());
            let nb_detail_json3 = CStr::from_ptr(nb_detail_ptr3).to_str().unwrap().to_string();
            notator_string_free(nb_detail_ptr3);
            let nb_detail3: serde_json::Value = serde_json::from_str(&nb_detail_json3).unwrap();
            assert_eq!(
                nb_detail3["pages"].as_array().unwrap().len(),
                4,
                "preloaded neighbor page concurrent edit must create conflict copy instead of overwriting eng_a"
            );

            // Regression (round-4 P1 & P2): navigating away & back to a cached page in a single writer
            // must NOT create a false conflict copy, and navigating away & back in eng_b must keep its conflict redirect.
            assert!(notator_page_open(eng_a, p0_id.as_ptr()));
            assert!(notator_page_open(eng_a, p2_id.as_ptr()));
            notator_stroke_begin(
                eng_a,
                NotatorInputSample { x: 20.0, y: 80.0, timestamp: 1.2, force: 0.5, ..Default::default() },
            );
            let ta2 = [NotatorInputSample { x: 70.0, y: 85.0, timestamp: 1.22, force: 0.5, ..Default::default() }];
            notator_stroke_append(eng_a, ta2.as_ptr(), ta2.len());
            notator_stroke_end(eng_a);
            assert!(notator_saves_flush(eng_a));

            assert!(notator_page_open(eng_b, p0_id.as_ptr()));
            assert!(notator_page_open(eng_b, p2_id.as_ptr()));
            notator_stroke_begin(
                eng_b,
                NotatorInputSample { x: 120.0, y: 140.0, timestamp: 1.3, force: 0.5, ..Default::default() },
            );
            let tb2 = [NotatorInputSample { x: 170.0, y: 145.0, timestamp: 1.32, force: 0.5, ..Default::default() }];
            notator_stroke_append(eng_b, tb2.as_ptr(), tb2.len());
            notator_stroke_end(eng_b);
            assert!(notator_saves_flush(eng_b));

            let nb_detail_ptr4 = notator_notebook_get_json(eng_a, nb_id_c.as_ptr());
            let nb_detail_json4 = CStr::from_ptr(nb_detail_ptr4).to_str().unwrap().to_string();
            notator_string_free(nb_detail_ptr4);
            let nb_detail4: serde_json::Value = serde_json::from_str(&nb_detail_json4).unwrap();
            assert_eq!(
                nb_detail4["pages"].as_array().unwrap().len(),
                4,
                "returning to cached pages in eng_a or eng_b must not multiply conflict copies"
            );

            // Regression (round-4 P1): a stale clear from a sibling engine must NOT erase concurrent ink!
            let p3_ptr = notator_page_add(
                eng_a,
                nb_id_c.as_ptr(),
                NotatorPaperSurface::PurePaper,
                NotatorPaperTemplate::Blank,
                612.0,
                792.0,
            );
            let p3_json = CStr::from_ptr(p3_ptr).to_str().unwrap().to_string();
            notator_string_free(p3_ptr);
            let p3_val: serde_json::Value = serde_json::from_str(&p3_json).unwrap();
            let p3_id = CString::new(p3_val["id"].as_str().unwrap()).unwrap();
            assert!(notator_page_open(eng_a, p3_id.as_ptr()));
            notator_stroke_begin(
                eng_a,
                NotatorInputSample { x: 10.0, y: 10.0, timestamp: 2.0, force: 0.5, ..Default::default() },
            );
            let tc0 = [NotatorInputSample { x: 50.0, y: 10.0, timestamp: 2.02, force: 0.5, ..Default::default() }];
            notator_stroke_append(eng_a, tc0.as_ptr(), tc0.len());
            notator_stroke_end(eng_a);
            assert!(notator_saves_flush(eng_a));

            // Both engines observe 1 stroke on p3.
            assert!(notator_page_open(eng_b, p3_id.as_ptr()));
            assert_eq!(notator_page_stroke_count(eng_b), 1);

            // eng_a adds a second stroke and flushes.
            notator_stroke_begin(
                eng_a,
                NotatorInputSample { x: 10.0, y: 40.0, timestamp: 2.1, force: 0.5, ..Default::default() },
            );
            let tc1 = [NotatorInputSample { x: 50.0, y: 40.0, timestamp: 2.12, force: 0.5, ..Default::default() }];
            notator_stroke_append(eng_a, tc1.as_ptr(), tc1.len());
            notator_stroke_end(eng_a);
            assert!(notator_saves_flush(eng_a));

            // eng_b performs a stale clear (emptying p3) and flushes -> eng_a's 2 strokes on p3 MUST survive!
            let _ = notator_page_clear(eng_b);
            assert_eq!(notator_page_stroke_count(eng_b), 0);
            assert!(notator_saves_flush(eng_b));

            let eng_verify = notator_engine_new(c_db_path.as_ptr());
            assert!(notator_page_open(eng_verify, p3_id.as_ptr()));
            assert_eq!(
                notator_page_stroke_count(eng_verify),
                2,
                "stale clear from sibling engine must preserve concurrent committed ink on original page"
            );
            notator_engine_free(eng_verify);

            notator_engine_free(eng_b);
            notator_engine_free(eng_a);
        }

        let _ = std::fs::remove_dir_all(&dir);
    }
}
