//! Panic-safe, null-checked C ABI matching `include/notator_core.h`.

use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;

use serde::Serialize;

use crate::document::NotatorEngine;
use crate::shape::ShapeSnapOptions;
use crate::types::{
    NotatorBrushConfig, NotatorEstimationUpdateResult, NotatorInkVertex, NotatorInputSample,
    NotatorPaperSurface, NotatorPaperTemplate, NotatorPoint2D, NotatorRect, NotatorRenderPass,
    NotatorStrokeUpdateResult,
};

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
}
