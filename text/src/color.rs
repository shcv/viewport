//! Letters in color, such as emoji: pictures in the font, for a few sizes.
use harfrust::{Font, GlyphId, font::glyph::bitmap::Pixels};

const MAX_SIDE: u32 = 8192;

/// Straight red, green, blue and opacity, a byte each.
pub struct Picture {
    pub width: u32,
    pub height: u32,
    pub pixels: Vec<u8>,
}

/// Decodes a PNG of at most `most` pixels, whatever kind of color it has.
pub fn decode_png(data: &[u8], most: usize) -> Option<Picture> {
    let mut decoder = png::Decoder::new(std::io::Cursor::new(data));
    decoder.set_transformations(png::Transformations::normalize_to_color8());
    let mut reader = decoder.read_info().ok()?;
    let (width, height) = (reader.info().width, reader.info().height);
    let count = (width as usize).checked_mul(height as usize)?;
    if count == 0 || count > most || width > MAX_SIDE || height > MAX_SIDE { return None; }
    let mut raw = vec![0; reader.output_buffer_size()?];
    let kind = reader.next_frame(&mut raw).ok()?.color_type;
    let pixels: Vec<u8> = match kind {
        png::ColorType::Rgba => { raw.truncate(count * 4); raw }
        png::ColorType::Rgb => raw.chunks_exact(3).flat_map(|p| [p[0], p[1], p[2], 255]).collect(),
        png::ColorType::GrayscaleAlpha => raw.chunks_exact(2).flat_map(|p| [p[0], p[0], p[0], p[1]]).collect(),
        png::ColorType::Grayscale => raw.iter().flat_map(|&v| [v, v, v, 255]).collect(),
        png::ColorType::Indexed => return None,
    };
    (pixels.len() == count * 4).then_some(Picture { width, height, pixels })
}

/// A letter's picture, not much larger than needed for this size, with where
/// it goes: pixels from the pen to its left, from the baseline up to its top,
/// and how many pixels there are to the em.
pub fn letter(font: &Font, id: GlyphId, size: f32) -> Option<(Picture, f32, f32, f32)> {
    let found = font.bitmap_strikes().select_bitmap(id, Some(size))?;
    let mut picture = match found.pixels() {
        Pixels::Png(data) => decode_png(data, 1 << 20)?,
        Pixels::Bgra(data) => {
            // Undo the multiplication by the opacity.
            let straight = |c: u8, a: u8| if a == 0 { 0 } else { (u32::from(c) * 255 / u32::from(a)).min(255) as u8 };
            let pixels = data.data().chunks_exact(4).flat_map(|p| [straight(p[2], p[3]), straight(p[1], p[3]), straight(p[0], p[3]), p[3]]).collect();
            Picture { width: data.width(), height: data.height(), pixels }
        }
        Pixels::Mask(_) => return None,
    };
    let e = found.extents();
    let units = f32::from(font.units_per_em());
    // The picture itself says how large it is, not only the table.
    let mut per_em = picture.width as f32 * units / e.width.max(1.);
    while per_em >= size * 2. && picture.width > 1 && picture.height > 1 {
        picture = halved(&picture);
        per_em /= 2.;
    }
    Some((picture, e.x_bearing / units * per_em, e.y_bearing / units * per_em, per_em))
}

/// Half the size. Clear pixels do not darken the edge.
fn halved(p: &Picture) -> Picture {
    let (width, height) = (p.width / 2, p.height / 2);
    let mut pixels = Vec::with_capacity((width * height * 4) as usize);
    for y in 0..height {
        for x in 0..width {
            let mut sum = [0u32; 4];
            for (dx, dy) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
                let at = (((y * 2 + dy) * p.width + x * 2 + dx) * 4) as usize;
                let a = u32::from(p.pixels[at + 3]);
                for (to, from) in sum.iter_mut().zip(&p.pixels[at..at + 3]) { *to += u32::from(*from) * a; }
                sum[3] += a;
            }
            for c in &sum[..3] { pixels.push(c.checked_div(sum[3]).unwrap_or(0) as u8); }
            pixels.push((sum[3] / 4) as u8);
        }
    }
    Picture { width, height, pixels }
}

/// Whether a character shows as a picture unless something says otherwise
/// (the Unicode property Emoji_Presentation).
pub fn emoji(c: char) -> bool {
    const RANGES: &[(u32, u32)] = &[
        (0x231a, 0x231b), (0x23e9, 0x23ec), (0x23f0, 0x23f0), (0x23f3, 0x23f3), (0x25fd, 0x25fe), (0x2614, 0x2615),
        (0x2648, 0x2653), (0x267f, 0x267f), (0x2693, 0x2693), (0x26a1, 0x26a1), (0x26aa, 0x26ab), (0x26bd, 0x26be),
        (0x26c4, 0x26c5), (0x26ce, 0x26ce), (0x26d4, 0x26d4), (0x26ea, 0x26ea), (0x26f2, 0x26f3), (0x26f5, 0x26f5),
        (0x26fa, 0x26fa), (0x26fd, 0x26fd), (0x2705, 0x2705), (0x270a, 0x270b), (0x2728, 0x2728), (0x274c, 0x274c),
        (0x274e, 0x274e), (0x2753, 0x2755), (0x2757, 0x2757), (0x2795, 0x2797), (0x27b0, 0x27b0), (0x27bf, 0x27bf),
        (0x2b1b, 0x2b1c), (0x2b50, 0x2b50), (0x2b55, 0x2b55), (0x1f004, 0x1f004), (0x1f0cf, 0x1f0cf), (0x1f18e, 0x1f18e),
        (0x1f191, 0x1f19a), (0x1f1e6, 0x1f1ff), (0x1f201, 0x1f201), (0x1f21a, 0x1f21a), (0x1f22f, 0x1f22f),
        (0x1f232, 0x1f236), (0x1f238, 0x1f23a), (0x1f250, 0x1f251), (0x1f300, 0x1f320), (0x1f32d, 0x1f335),
        (0x1f337, 0x1f37c), (0x1f37e, 0x1f393), (0x1f3a0, 0x1f3ca), (0x1f3cf, 0x1f3d3), (0x1f3e0, 0x1f3f0),
        (0x1f3f4, 0x1f3f4), (0x1f3f8, 0x1f43e), (0x1f440, 0x1f440), (0x1f442, 0x1f4fc), (0x1f4ff, 0x1f53d),
        (0x1f54b, 0x1f54e), (0x1f550, 0x1f567), (0x1f57a, 0x1f57a), (0x1f595, 0x1f596), (0x1f5a4, 0x1f5a4),
        (0x1f5fb, 0x1f64f), (0x1f680, 0x1f6c5), (0x1f6cc, 0x1f6cc), (0x1f6d0, 0x1f6d2), (0x1f6d5, 0x1f6d8),
        (0x1f6dc, 0x1f6df), (0x1f6eb, 0x1f6ec), (0x1f6f4, 0x1f6fc), (0x1f7e0, 0x1f7eb), (0x1f7f0, 0x1f7f0),
        (0x1f90c, 0x1f93a), (0x1f93c, 0x1f945), (0x1f947, 0x1f9ff), (0x1fa70, 0x1faff),
    ];
    let c = c as u32;
    c >= 0x231a && RANGES.binary_search_by(|&(a, b)| if b < c { std::cmp::Ordering::Less } else if a > c { std::cmp::Ordering::Greater } else { std::cmp::Ordering::Equal }).is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn encoded(kind: png::ColorType, width: u32, data: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        let mut e = png::Encoder::new(&mut out, width, 1);
        e.set_color(kind);
        e.write_header().unwrap().write_image_data(data).unwrap();
        out
    }

    #[test]
    fn png_of_every_kind_and_broken_ones() {
        let get = |kind, data: &[u8]| decode_png(&encoded(kind, 1, data), 100).unwrap().pixels;
        assert_eq!(get(png::ColorType::Rgba, &[1, 2, 3, 4]), [1, 2, 3, 4]);
        assert_eq!(get(png::ColorType::Rgb, &[1, 2, 3]), [1, 2, 3, 255]);
        assert_eq!(get(png::ColorType::GrayscaleAlpha, &[7, 9]), [7, 7, 7, 9]);
        assert_eq!(get(png::ColorType::Grayscale, &[7]), [7, 7, 7, 255]);
        let whole = encoded(png::ColorType::Rgba, 2, &[1; 8]);
        assert!(decode_png(&whole, 1).is_none());
        for end in 0..whole.len() - 12 { assert!(decode_png(&whole[..end], 100).is_none()); }
    }

    #[test]
    fn half_the_size_keeps_the_color_at_the_edge() {
        let p = halved(&Picture { width: 2, height: 2, pixels: [[200, 0, 0, 255], [0; 4], [200, 0, 0, 255], [0; 4]].concat() });
        assert_eq!(p.pixels, [200, 0, 0, 127]);
    }

    #[test]
    fn which_characters_are_pictures() {
        for c in ['🙂', '⌚', '🇯', '✅', '🫠'] { assert!(emoji(c), "{c}"); }
        for c in ['a', '1', '❤', '→', '☀', '日'] { assert!(!emoji(c), "{c}"); }
    }
}
