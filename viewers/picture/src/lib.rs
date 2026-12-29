//! Decodes pictures for the app beside this (main.zig).
use image::{DynamicImage, ImageDecoder, ImageReader, Limits};
use std::io::Cursor;

static mut SHOWN: Vec<u8> = Vec::new();

/// Decode `bytes`, turn it as the camera was held, and make it fit into
/// `most` by `most`. Returns the pixels, or null. `size` gets the size of the
/// file's picture and of the one that is returned.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn picture_decode(bytes: *const u8, len: usize, most: u32, size: *mut [u32; 4]) -> *const u8 {
    let bytes = unsafe { std::slice::from_raw_parts(bytes, len) };
    let Some((all, shown)) = decode(bytes, most) else { return std::ptr::null() };
    unsafe {
        *size = [all.0, all.1, shown.width(), shown.height()];
        let to = &mut *&raw mut SHOWN;
        *to = shown.into_rgba8().into_raw();
        to.as_ptr()
    }
}

fn decode(bytes: &[u8], most: u32) -> Option<((u32, u32), DynamicImage)> {
    let mut reader = ImageReader::new(Cursor::new(bytes)).with_guessed_format().ok()?;
    let mut limits = Limits::default();
    limits.max_alloc = Some(300 << 20);
    reader.limits(limits);
    let mut decoder = reader.into_decoder().ok()?;
    let turned = decoder.orientation().ok()?;
    let mut picture = DynamicImage::from_decoder(decoder).ok()?;
    let long = picture.width().max(picture.height());
    let whole = (picture.width(), picture.height());
    if long > most {
        // `thumbnail` takes the average of all pixels, which is what is needed here.
        picture = picture.thumbnail(most, most);
    }
    let before = (picture.width(), picture.height());
    picture.apply_orientation(turned);
    let swapped = before.0 != before.1 && (picture.width(), picture.height()) == (before.1, before.0);
    Some((if swapped { (whole.1, whole.0) } else { whole }, picture))
}
