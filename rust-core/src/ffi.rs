//! C ABI surface consumed by the Swift shell (see `include/prink.h`).
//!
//! Conventions:
//! * Every function taking a `PrInkDocument*` is safe to call with a null
//!   pointer (returns the documented error sentinel).
//! * Count-returning getters return `u32::MAX` on a null document.
//! * "Copy-out" calls (`*_points`, `*_ids`) write at most `capacity`
//!   elements; if `capacity` is too small they write nothing and return the
//!   required count, so Swift can size a reusable buffer in two calls.
//! * The document is behind a `Mutex`, so a background export/save may run
//!   concurrently with drawing; calls simply serialise briefly.
//! * No input is trusted: lengths, pointers, strings and floats are all
//!   validated before use, and nothing unwraps on untrusted data.

use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int};
use std::sync::Mutex;

use crate::geometry;
use crate::ink::{smooth_preview, InkDocument};

pub struct PrInkDocument {
    doc: Mutex<InkDocument>,
}

thread_local! {
    static LAST_ERROR: std::cell::RefCell<String> = const { std::cell::RefCell::new(String::new()) };
}

fn set_error(msg: &str) {
    LAST_ERROR.with(|e| *e.borrow_mut() = msg.to_string());
}

fn with_doc<T>(ptr: *const PrInkDocument, f: impl FnOnce(&mut InkDocument) -> T) -> Option<T> {
    if ptr.is_null() {
        return None;
    }
    let doc = unsafe { &*ptr };
    let mut guard = doc.doc.lock().unwrap_or_else(|p| p.into_inner());
    Some(f(&mut guard))
}

/// Fast slice from a raw pointer + count (`None` on a null pointer with a
/// non-zero count). An empty count never dereferences the pointer.
unsafe fn slice<'a, T>(ptr: *const T, count: usize) -> Option<&'a [T]> {
    if count == 0 {
        return Some(&[]);
    }
    if ptr.is_null() {
        return None;
    }
    Some(unsafe { std::slice::from_raw_parts(ptr, count) })
}

const ERR: c_int = -1;
const OK: c_int = 0;

#[no_mangle]
pub extern "C" fn prink_new() -> *mut PrInkDocument {
    Box::into_raw(Box::new(PrInkDocument {
        doc: Mutex::new(InkDocument::new()),
    }))
}

#[no_mangle]
pub extern "C" fn prink_free(ptr: *mut PrInkDocument) {
    if !ptr.is_null() {
        unsafe {
            drop(Box::from_raw(ptr));
        }
    }
}

#[no_mangle]
pub extern "C" fn prink_begin_stroke(
    ptr: *mut PrInkDocument,
    page: u32,
    color_argb: u32,
    base_width: f32,
    opacity: f32,
    start_time_ms: u64,
) -> u64 {
    with_doc(ptr, |d| d.begin_stroke(page, color_argb, base_width, opacity, start_time_ms))
        .unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn prink_extend_stroke(
    ptr: *mut PrInkDocument,
    id: u64,
    xs: *const f32,
    ys: *const f32,
    pressures: *const f32,
    t_ms: *const u32,
    count: u32,
) -> c_int {
    let n = count as usize;
    let (xs, ys, ps, ts) = unsafe {
        match (
            slice(xs, n),
            slice(ys, n),
            slice(pressures, n),
            slice(t_ms, n),
        ) {
            (Some(a), Some(b), Some(c), Some(d)) => (a, b, c, d),
            _ => return ERR,
        }
    };
    match with_doc(ptr, |d| d.extend_stroke(id, xs, ys, ps, ts)) {
        Some(Some(total)) => total as c_int,
        _ => ERR,
    }
}

#[no_mangle]
pub extern "C" fn prink_update_stroke_sample(
    ptr: *mut PrInkDocument,
    id: u64,
    sample_index: u32,
    x: f32,
    y: f32,
    pressure: f32,
) -> c_int {
    match with_doc(ptr, |d| {
        d.update_stroke_sample(id, sample_index as usize, x, y, pressure)
    }) {
        Some(true) => OK,
        _ => ERR,
    }
}

#[no_mangle]
pub extern "C" fn prink_finalize_stroke(
    ptr: *mut PrInkDocument,
    id: u64,
    epsilon: f32,
) -> c_int {
    match with_doc(ptr, |d| d.finalize_stroke(id, epsilon)) {
        Some(Some(total)) => total as c_int,
        _ => ERR,
    }
}

#[no_mangle]
pub extern "C" fn prink_cancel_stroke(ptr: *mut PrInkDocument, id: u64) -> c_int {
    match with_doc(ptr, |d| d.cancel_stroke(id)) {
        Some(true) => OK,
        _ => ERR,
    }
}

#[no_mangle]
pub extern "C" fn prink_stroke_page(ptr: *mut PrInkDocument, id: u64) -> u32 {
    with_doc(ptr, |d| d.get(id).map(|s| s.page))
        .flatten()
        .unwrap_or(u32::MAX)
}

#[no_mangle]
pub extern "C" fn prink_stroke_color(ptr: *mut PrInkDocument, id: u64) -> u32 {
    with_doc(ptr, |d| d.get(id).map(|s| s.color_argb))
        .flatten()
        .unwrap_or(u32::MAX)
}

#[no_mangle]
pub extern "C" fn prink_stroke_base_width(ptr: *mut PrInkDocument, id: u64) -> f32 {
    with_doc(ptr, |d| d.get(id).map(|s| s.base_width))
        .flatten()
        .unwrap_or(f32::NAN)
}

#[no_mangle]
pub extern "C" fn prink_stroke_opacity(ptr: *mut PrInkDocument, id: u64) -> f32 {
    with_doc(ptr, |d| d.get(id).map(|s| s.opacity))
        .flatten()
        .unwrap_or(f32::NAN)
}

#[no_mangle]
pub extern "C" fn prink_stroke_point_count(ptr: *mut PrInkDocument, id: u64) -> u32 {
    with_doc(ptr, |d| d.get(id).map(|s| s.points.len() as u32))
        .flatten()
        .unwrap_or(u32::MAX)
}

/// Copies one stroke's channels into caller buffers. Returns the point count
/// (writing only when `capacity >= count`); `u32::MAX` on error.
#[no_mangle]
pub extern "C" fn prink_stroke_points(
    ptr: *mut PrInkDocument,
    id: u64,
    out_x: *mut f32,
    out_y: *mut f32,
    out_pressure: *mut f32,
    out_width: *mut f32,
    capacity: u32,
) -> u32 {
    let cap = capacity as usize;
    let result = with_doc(ptr, |d| {
        let s = d.get(id)?;
        if s.deleted {
            return None;
        }
        let n = s.points.len();
        if cap < n {
            return Some(n as u32);
        }
        // Validate every out pointer before writing anything.
        for p in [out_x, out_y, out_pressure, out_width] {
            if n > 0 && p.is_null() {
                return None;
            }
        }
        if n > 0 {
            unsafe {
                std::ptr::copy_nonoverlapping(s.points.x.as_ptr(), out_x, n);
                std::ptr::copy_nonoverlapping(s.points.y.as_ptr(), out_y, n);
                std::ptr::copy_nonoverlapping(s.points.pressure.as_ptr(), out_pressure, n);
                std::ptr::copy_nonoverlapping(s.points.width.as_ptr(), out_width, n);
            }
        }
        Some(n as u32)
    });
    match result {
        Some(Some(n)) => n,
        _ => u32::MAX,
    }
}

/// Writes bounds (minX, minY, maxX, maxY in page points) into `out4`.
#[no_mangle]
pub extern "C" fn prink_stroke_bounds(
    ptr: *mut PrInkDocument,
    id: u64,
    out4: *mut f32,
) -> c_int {
    if out4.is_null() {
        return ERR;
    }
    match with_doc(ptr, |d| d.get(id).map(|s| s.bounds)) {
        Some(Some(b)) => {
            unsafe {
                std::ptr::copy_nonoverlapping([b.0, b.1, b.2, b.3].as_ptr(), out4, 4);
            }
            OK
        }
        _ => ERR,
    }
}

fn copy_ids(ids: &[u64], out: *mut u64, capacity: u32) -> u32 {
    let cap = capacity as usize;
    if cap < ids.len() {
        return ids.len() as u32;
    }
    if !ids.is_empty() {
        if out.is_null() {
            return u32::MAX;
        }
        unsafe {
            std::ptr::copy_nonoverlapping(ids.as_ptr(), out, ids.len());
        }
    }
    ids.len() as u32
}

#[no_mangle]
pub extern "C" fn prink_page_stroke_ids(
    ptr: *mut PrInkDocument,
    page: u32,
    out_ids: *mut u64,
    capacity: u32,
) -> u32 {
    match with_doc(ptr, |d| d.page_stroke_ids(page)) {
        Some(ids) => copy_ids(&ids, out_ids, capacity),
        None => u32::MAX,
    }
}

#[no_mangle]
pub extern "C" fn prink_visible_stroke_ids(
    ptr: *mut PrInkDocument,
    page: u32,
    min_x: f32,
    min_y: f32,
    max_x: f32,
    max_y: f32,
    out_ids: *mut u64,
    capacity: u32,
) -> u32 {
    match with_doc(ptr, |d| d.visible_stroke_ids(page, (min_x, min_y, max_x, max_y))) {
        Some(ids) => copy_ids(&ids, out_ids, capacity),
        None => u32::MAX,
    }
}

#[no_mangle]
pub extern "C" fn prink_erase_at(
    ptr: *mut PrInkDocument,
    page: u32,
    x: f32,
    y: f32,
    radius: f32,
) -> u32 {
    with_doc(ptr, |d| d.erase_at(page, x, y, radius).len() as u32).unwrap_or(u32::MAX)
}

#[no_mangle]
pub extern "C" fn prink_erase_segment(
    ptr: *mut PrInkDocument,
    page: u32,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    radius: f32,
    merge_undo: c_int,
) -> u32 {
    with_doc(ptr, |d| {
        d.erase_segment(page, x0, y0, x1, y1, radius, merge_undo != 0)
            .len() as u32
    })
    .unwrap_or(u32::MAX)
}

#[no_mangle]
pub extern "C" fn prink_clear_page(ptr: *mut PrInkDocument, page: u32) -> u32 {
    with_doc(ptr, |d| d.clear_page(page) as u32).unwrap_or(u32::MAX)
}

#[no_mangle]
pub extern "C" fn prink_undo(ptr: *mut PrInkDocument) -> u64 {
    with_doc(ptr, |d| d.undo()).flatten().unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn prink_redo(ptr: *mut PrInkDocument) -> u64 {
    with_doc(ptr, |d| d.redo()).flatten().unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn prink_can_undo(ptr: *mut PrInkDocument) -> c_int {
    match with_doc(ptr, |d| d.can_undo()) {
        Some(true) => 1,
        Some(false) => 0,
        None => ERR,
    }
}

#[no_mangle]
pub extern "C" fn prink_can_redo(ptr: *mut PrInkDocument) -> c_int {
    match with_doc(ptr, |d| d.can_redo()) {
        Some(true) => 1,
        Some(false) => 0,
        None => ERR,
    }
}

#[no_mangle]
pub extern "C" fn prink_version(ptr: *mut PrInkDocument) -> u64 {
    with_doc(ptr, |d| d.version()).unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn prink_stroke_count(ptr: *mut PrInkDocument) -> u32 {
    with_doc(ptr, |d| d.stroke_count() as u32).unwrap_or(u32::MAX)
}

fn path_from_cstr(ptr: *const c_char) -> Option<std::path::PathBuf> {
    if ptr.is_null() {
        return None;
    }
    let cstr = unsafe { CStr::from_ptr(ptr) };
    cstr.to_str().ok().map(std::path::PathBuf::from)
}

/// Serialise under the lock, then write the file without holding it, so a
/// background save never stalls the drawing path for disk time.
#[no_mangle]
pub extern "C" fn prink_save(ptr: *mut PrInkDocument, path: *const c_char) -> c_int {
    let Some(path) = path_from_cstr(path) else {
        set_error("prink_save: null/invalid path");
        return ERR;
    };
    let bytes = match with_doc(ptr, |d| d.to_bytes()) {
        Some(b) => b,
        None => {
            set_error("prink_save: null document");
            return ERR;
        }
    };
    match crate::storage::write_atomic(&path, &bytes) {
        Ok(()) => OK,
        Err(e) => {
            set_error(&format!("prink_save: {e}"));
            ERR
        }
    }
}

#[no_mangle]
pub extern "C" fn prink_load(path: *const c_char) -> *mut PrInkDocument {
    let Some(path) = path_from_cstr(path) else {
        set_error("prink_load: null/invalid path");
        return std::ptr::null_mut();
    };
    match InkDocument::load_from_path(&path) {
        Ok(doc) => Box::into_raw(Box::new(PrInkDocument {
            doc: Mutex::new(doc),
        })),
        Err(e) => {
            set_error(&format!("prink_load: {e}"));
            std::ptr::null_mut()
        }
    }
}

/// Copies the last FFI error message into `buf` (NUL-terminated when there is
/// room). Returns the message length.
#[no_mangle]
pub extern "C" fn prink_last_error(buf: *mut c_char, capacity: u32) -> u32 {
    let msg = LAST_ERROR.with(|e| e.borrow().clone());
    let len = msg.len() as u32;
    if !buf.is_null() && capacity > 0 {
        let cap = capacity as usize;
        let bytes = msg.as_bytes();
        let n = bytes.len().min(cap - 1);
        unsafe {
            std::ptr::copy_nonoverlapping(bytes.as_ptr(), buf as *mut u8, n);
            *buf.add(n) = 0;
        }
    }
    len
}

/// Smooth + simplify a predicted tail without touching the document.
/// Returns the output point count; if capacity is too small, returns the
/// required count (cap the input — predicted tails are a handful of points).
#[no_mangle]
pub extern "C" fn prink_smooth_preview(
    xs: *const f32,
    ys: *const f32,
    count: u32,
    epsilon: f32,
    out_x: *mut f32,
    out_y: *mut f32,
    capacity: u32,
) -> u32 {
    let n = count as usize;
    let (xs, ys) = unsafe {
        match (slice(xs, n), slice(ys, n)) {
            (Some(a), Some(b)) => (a, b),
            _ => return u32::MAX,
        }
    };
    let (sx, sy) = smooth_preview(xs, ys, epsilon);
    let cap = capacity as usize;
    if cap < sx.len() {
        return sx.len() as u32;
    }
    if !sx.is_empty() {
        if out_x.is_null() || out_y.is_null() {
            return u32::MAX;
        }
        unsafe {
            std::ptr::copy_nonoverlapping(sx.as_ptr(), out_x, sx.len());
            std::ptr::copy_nonoverlapping(sy.as_ptr(), out_y, sy.len());
        }
    }
    sx.len() as u32
}

/// In-place batch conversion of display coordinates to native PDF
/// coordinates (see `geometry::display_to_pdf_points`).
#[no_mangle]
pub extern "C" fn prink_display_to_pdf(
    xs: *mut f32,
    ys: *mut f32,
    count: u32,
    page_w: f32,
    page_h: f32,
    rotation_deg: c_int,
) -> c_int {
    let n = count as usize;
    if n == 0 {
        return OK;
    }
    if xs.is_null() || ys.is_null() || !page_w.is_finite() || !page_h.is_finite() {
        return ERR;
    }
    let xs_slice = unsafe { std::slice::from_raw_parts_mut(xs, n) };
    let ys_slice = unsafe { std::slice::from_raw_parts_mut(ys, n) };
    geometry::display_to_pdf_points(xs_slice, ys_slice, page_w, page_h, rotation_deg);
    OK
}

/// Convenience for Swift: create a C string that the caller must free with
/// `prink_string_free` (used for the designated save/load path building).
#[no_mangle]
pub extern "C" fn prink_string_dup(s: *const c_char) -> *mut c_char {
    if s.is_null() {
        return std::ptr::null_mut();
    }
    let cstr = unsafe { CStr::from_ptr(s) };
    match CString::new(cstr.to_bytes()) {
        Ok(c) => c.into_raw(),
        Err(_) => std::ptr::null_mut(),
    }
}

#[no_mangle]
pub extern "C" fn prink_string_free(s: *mut c_char) {
    if !s.is_null() {
        unsafe {
            drop(CString::from_raw(s));
        }
    }
}
