//! Native C adapters. Layout and interaction stay in libviewport_ui. The
//! runtime offers the text table, offscreen targets and an optional window.
//! Public lifetimes and ownership are specified in include/viewport_runtime.h.
use std::{
    cell::RefCell,
    ffi::{CStr, CString, c_char},
    panic::{AssertUnwindSafe, catch_unwind},
    ptr,
};
use viewport_text::c::{Context, Table};

mod device;
pub mod painter;
pub use viewport_gfx as gfx;
#[cfg(any(feature = "desktop", target_arch = "wasm32"))]
mod callback;
#[cfg(target_arch = "wasm32")]
mod web;
#[cfg(all(feature = "desktop", not(target_arch = "wasm32")))]
mod window;

thread_local! { static ERROR: RefCell<CString> = RefCell::default(); }

fn guard<T>(failure: T, f: impl FnOnce() -> Result<T, String>) -> T {
    let result = catch_unwind(AssertUnwindSafe(f)).unwrap_or_else(|_| Err("viewport runtime panicked".into()));
    match result {
        Ok(value) => value,
        Err(e) => {
            ERROR.with(|last| *last.borrow_mut() = CString::new(e.replace('\0', " ")).unwrap_or_default());
            failure
        }
    }
}

unsafe fn string<'a>(raw: *const c_char) -> Result<&'a str, String> {
    if raw.is_null() { return Err("missing string".into()); }
    // SAFETY: the caller supplies a NUL-terminated name.
    unsafe { CStr::from_ptr(raw) }.to_str().map_err(|e| e.to_string())
}

#[unsafe(no_mangle)]
pub extern "C" fn vp_runtime_version() -> u32 { 9 }

#[unsafe(no_mangle)]
pub extern "C" fn vp_runtime_error() -> *const c_char {
    ERROR.with(|last| last.borrow().as_ptr())
}

/// # Safety
/// The table must be writable and may only be used until vp_text_free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn vp_text_new(table: *mut Table) -> *mut Context {
    guard(ptr::null_mut(), || {
        if table.is_null() { return Err("missing text table".into()); }
        let context = Box::into_raw(Box::new(Context::default()));
        // SAFETY: validated output pointer, uniquely owned context.
        unsafe { table.write(Table::new(context)) };
        Ok(context)
    })
}

/// # Safety
/// Pass a live, exclusive text context, a NUL-terminated family name and
/// len readable font bytes. The data is copied before returning.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn vp_text_add_font(context: *mut Context, family: *const c_char, data: *const u8, len: usize) -> i32 {
    guard(-1, || {
        if data.is_null() || len == 0 || len > 32 * 1024 * 1024 { return Err("invalid font data".into()); }
        // SAFETY: borrowed inputs and exclusive context as specified above.
        let cx = unsafe { context.as_mut() }.ok_or("missing text context")?;
        let name = unsafe { string(family)? };
        let font = unsafe { std::slice::from_raw_parts(data, len) };
        cx.engine.add_font(name, font.to_vec())?;
        Ok(0)
    })
}

/// # Safety
/// A non-null pointer must be a live context from vp_text_new. No table
/// or viewer may use it after this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn vp_text_free(context: *mut Context) {
    if !context.is_null() {
        // SAFETY: caller returns exclusive ownership to the allocator.
        unsafe { drop(Box::from_raw(context)) };
    }
}

const ALIGN: usize = 16;

#[unsafe(no_mangle)]
pub extern "C" fn vp_alloc(bytes: usize) -> *mut std::ffi::c_void {
    let Some(total) = bytes.checked_add(ALIGN) else { return ptr::null_mut(); };
    let Ok(layout) = std::alloc::Layout::from_size_align(total, ALIGN) else { return ptr::null_mut(); };
    // SAFETY: nonzero layout and storage for the aligned length prefix.
    unsafe {
        let raw = std::alloc::alloc(layout);
        if raw.is_null() { return ptr::null_mut(); }
        raw.cast::<usize>().write(total);
        raw.add(ALIGN).cast()
    }
}

/// # Safety
/// `data` has len readable bytes and the outputs are writable. The result is
/// released through vp_free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn vp_decode_png(data: *const u8, len: usize, width: *mut u32, height: *mut u32) -> *mut u8 {
    if data.is_null() || width.is_null() || height.is_null() { return ptr::null_mut(); }
    // SAFETY: as specified above.
    let found = viewport_text::decode_png(unsafe { std::slice::from_raw_parts(data, len) }, 64 << 20);
    let Some(p) = found else { return ptr::null_mut() };
    let out = vp_alloc(p.pixels.len()).cast::<u8>();
    if !out.is_null() {
        // SAFETY: just allocated with this size.
        unsafe {
            ptr::copy_nonoverlapping(p.pixels.as_ptr(), out, p.pixels.len());
            *width = p.width;
            *height = p.height;
        }
    }
    out
}

/// # Safety
/// Accepts NULL or the exact, still-live result of vp_alloc once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn vp_free(memory: *mut std::ffi::c_void) {
    if !memory.is_null() {
        // SAFETY: same layout and original allocation as in vp_alloc.
        unsafe {
            let raw = memory.cast::<u8>().sub(ALIGN);
            let total = raw.cast::<usize>().read();
            std::alloc::dealloc(raw, std::alloc::Layout::from_size_align_unchecked(total, ALIGN));
        }
    }
}
