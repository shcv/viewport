//! Draws the pages of a PDF for the app beside this (main.zig).
use hayro::hayro_interpret::InterpreterSettings;
use hayro::hayro_syntax::Pdf;
use hayro::vello_cpu::color::palette::css::WHITE;
use hayro::{PixmapSettings, RenderCache, RenderSettings, render};

struct Open {
    pdf: &'static Pdf,
    /// Fonts and pictures that several pages share.
    cache: RenderCache<'static>,
    shown: Vec<u8>,
}

static mut OPEN: Option<Open> = None;

fn open() -> Option<&'static mut Open> {
    // There is one thread, and nothing here calls the app.
    unsafe { (*&raw mut OPEN).as_mut() }
}

/// Returns how many pages it has, or 0 if it cannot be read. Only one can be
/// open, once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdf_open(bytes: *const u8, len: usize) -> u32 {
    let bytes = unsafe { std::slice::from_raw_parts(bytes, len) }.to_vec();
    let Ok(pdf) = Pdf::new(bytes) else { return 0 };
    let pdf: &'static Pdf = Box::leak(Box::new(pdf));
    unsafe { *&raw mut OPEN = Some(Open { pdf, cache: RenderCache::new(), shown: Vec::new() }) };
    pdf.pages().len() as u32
}

/// The size of a page, in points.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdf_size(page: u32, size: *mut [f32; 2]) {
    let Some(page) = open().and_then(|o| o.pdf.pages().get(page as usize)) else { return };
    let (width, height) = page.render_dimensions();
    unsafe { *size = [width, height] };
}

/// Draw a page `scale` times as large. Returns its pixels, valid until the
/// next call, or null.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pdf_draw(page: u32, scale: f32, size: *mut [u32; 2]) -> *const u8 {
    let Some(o) = open() else { return std::ptr::null() };
    let Some(page) = o.pdf.pages().get(page as usize) else { return std::ptr::null() };
    let pixels = render(page, &o.cache, &InterpreterSettings::default(), &RenderSettings::default(), &PixmapSettings { x_scale: scale, y_scale: scale, bg_color: WHITE });
    unsafe { *size = [pixels.width().into(), pixels.height().into()] };
    // On white nothing is transparent, so these are plain colors.
    o.shown.clear();
    o.shown.extend_from_slice(pixels.data_as_u8_slice());
    o.shown.as_ptr()
}
