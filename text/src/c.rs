//! The C interface: a table of functions, so the caller need not link this
//! crate by name. `zig/src/viewer/shared_text.zig` declares the same table.
//!
//! Text is UTF-8; broken bytes are treated as "?". Returned pointers stay valid
//! until the same function is called again. Not safe to share between threads.
//!
//! Flags and small numbers are `u32`: Zig does not clear the upper bits of a
//! narrower argument, and optimized Rust relies on them being clear.

use crate::{DEFAULT_SIZE, Engine, Glyph, Image, Line, Span, Style, WeightRun};
use std::{borrow::Cow, rc::Rc};

/// An engine with the results it last handed out.
#[derive(Default)]
pub struct Context {
    pub engine: Engine,
    glyphs: Vec<Glyph>,
    lines: Vec<Line>,
    spans: Vec<Span>,
    image: Option<Rc<Image>>,
}

#[repr(C)]
pub struct Metrics {
    pub width: f32,
    pub line_height: f32,
    pub baseline: f32,
}

#[repr(C)]
pub struct Drawn {
    pub pixels: *const u8,
    pub width: u32,
    pub height: u32,
    pub left: i32,
    pub top: i32,
    /// See `Image::color`. Zero for a letter without color.
    pub per_em: f32,
}

#[repr(C)]
pub struct Table {
    pub context: *mut Context,
    pub measure: unsafe extern "C" fn(*mut Context, *const u8, usize, f32, u32, u32, *mut Metrics),
    pub shape: unsafe extern "C" fn(*mut Context, *const u8, usize, f32, u32, u32, *mut usize) -> *const Glyph,
    pub wrap: unsafe extern "C" fn(*mut Context, *const u8, usize, f32, u32, u32, f32, *mut usize) -> *const Line,
    /// Returns 0 if the glyph cannot be drawn. The size is in pixels.
    pub draw: unsafe extern "C" fn(*mut Context, u32, f32, u32, u32, *mut Drawn) -> u32,
    /// The number of the font added under this name, or -1.
    pub find: unsafe extern "C" fn(*mut Context, *const u8, usize) -> i32,
    pub spans: unsafe extern "C" fn(*mut Context, *const u8, usize, f32, u32, u32, *mut usize) -> *const Span,
    pub wrap_runs: unsafe extern "C" fn(*mut Context, *const u8, usize, f32, u32, *const WeightRun, usize, f32, *mut usize) -> *const Line,
}

impl Table {
    /// `context` must stay in place while the table is in use.
    pub fn new(context: *mut Context) -> Self {
        Self { context, measure, shape, wrap, draw, find, spans, wrap_runs }
    }
}

/// Replaces broken bytes one for one, so offsets still match the caller's.
fn clean(mut bytes: &[u8]) -> Cow<'_, str> {
    let error = match std::str::from_utf8(bytes) {
        Ok(text) => return text.into(),
        Err(e) => e,
    };
    let mut out = String::with_capacity(bytes.len());
    let mut next = Some(error);
    while let Some(e) = next {
        let bad = e.valid_up_to() + e.error_len().unwrap_or(bytes.len() - e.valid_up_to());
        out.push_str(std::str::from_utf8(&bytes[..e.valid_up_to()]).unwrap_or_default());
        out.extend(std::iter::repeat_n('?', bad - e.valid_up_to()));
        bytes = &bytes[bad..];
        next = std::str::from_utf8(bytes).err();
    }
    out.push_str(std::str::from_utf8(bytes).unwrap_or_default());
    out.into()
}

unsafe fn text<'a>(at: *const u8, len: usize) -> Cow<'a, str> {
    if len == 0 {
        return "".into();
    }
    // SAFETY: the caller passes `len` readable bytes that outlive the call.
    clean(unsafe { std::slice::from_raw_parts(at, len) })
}

/// `look` has the weight in its low 16 bits, 0 for normal, and italic in bit 16.
fn style(size: f32, look: u32, font: u32) -> Style {
    let weight = match look as u16 {
        0 => crate::NORMAL,
        w => w,
    };
    Style { size: if size.is_finite() && size > 0. { size } else { DEFAULT_SIZE }, weight, italic: look >> 16 & 1 != 0, font }
}

unsafe extern "C" fn measure(cx: *mut Context, at: *const u8, len: usize, size: f32, look: u32, font: u32, out: *mut Metrics) {
    let style = style(size, look, font);
    // SAFETY: the caller passes a live context, readable text and a writable result.
    unsafe {
        let engine = &mut (*cx).engine;
        let width = engine.measure(&text(at, len), style);
        out.write(Metrics { width, line_height: engine.line_height(style.size), baseline: engine.baseline(style.size, font) });
    }
}

unsafe extern "C" fn shape(
    cx: *mut Context, at: *const u8, len: usize, size: f32, look: u32, font: u32, count: *mut usize,
) -> *const Glyph {
    // SAFETY: as in `measure`.
    unsafe {
        let cx = &mut *cx;
        cx.glyphs = cx.engine.shape(&text(at, len), style(size, look, font));
        count.write(cx.glyphs.len());
        cx.glyphs.as_ptr()
    }
}

unsafe extern "C" fn spans(
    cx: *mut Context, at: *const u8, len: usize, size: f32, look: u32, font: u32, count: *mut usize,
) -> *const Span {
    // SAFETY: as in `measure`. The caller copies the slice before the next call.
    unsafe {
        let cx = &mut *cx;
        cx.spans = cx.engine.spans(&text(at, len), style(size, look, font));
        count.write(cx.spans.len());
        cx.spans.as_ptr()
    }
}

unsafe extern "C" fn wrap(
    cx: *mut Context, at: *const u8, len: usize, size: f32, look: u32, font: u32, max_width: f32, count: *mut usize,
) -> *const Line {
    // SAFETY: as in `measure`.
    unsafe {
        let cx = &mut *cx;
        cx.lines = cx.engine.wrap(&text(at, len), style(size, look, font), max_width);
        count.write(cx.lines.len());
        cx.lines.as_ptr()
    }
}

unsafe extern "C" fn wrap_runs(
    cx: *mut Context, at: *const u8, len: usize, size: f32, font: u32, runs: *const WeightRun, nr: usize, width: f32, count: *mut usize,
) -> *const Line {
    // SAFETY: as in measure. The run array is borrowed only for this call.
    unsafe {
        let cx = &mut *cx;
        let runs = if nr == 0 { &[] } else { std::slice::from_raw_parts(runs, nr) };
        let prepared = cx.engine.prepare_runs(&text(at, len), crate::NORMAL, font, runs);
        cx.lines = prepared.wrap(style(size, 0, font).size, width);
        count.write(cx.lines.len());
        cx.lines.as_ptr()
    }
}

unsafe extern "C" fn draw(cx: *mut Context, id: u32, size: f32, look: u32, quarter: u32, out: *mut Drawn) -> u32 {
    // SAFETY: as in `measure`.
    unsafe {
        let cx = &mut *cx;
        cx.image = cx.engine.draw(id, style(size, look, 0), quarter.min(3) as u8);
        let Some(i) = &cx.image else { return 0 };
        out.write(Drawn { pixels: i.pixels.as_ptr(), width: i.width, height: i.height, left: i.left, top: i.top, per_em: i.color.unwrap_or(0.) });
        1
    }
}

unsafe extern "C" fn find(cx: *mut Context, at: *const u8, len: usize) -> i32 {
    // SAFETY: as in `measure`.
    unsafe { (*cx).engine.find(&text(at, len)).map_or(-1, |i| i as i32) }
}

#[cfg(test)]
mod tests {
    #[test]
    fn broken_bytes_keep_offsets() {
        assert_eq!(super::clean(b"ab\xffc\xe2\x82"), "ab?c??");
        assert_eq!(super::clean("é".as_bytes()), "é");
    }
}
