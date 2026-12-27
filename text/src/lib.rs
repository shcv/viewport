//! Viewport's text engine.
//!
//! Work is split in two. *Preparing* a text shapes it once and records the
//! width of every piece between possible line breaks. *Wrapping* it to a width
//! is then plain arithmetic, so resizing does no font work.
//!
//! Widths are kept per em and are never fitted to pixels, so neither the
//! display scale nor the platform can move a line break.

pub mod c;
mod color;
pub use color::{Picture, decode_png};
mod editing;
pub use editing::Span;

use harfrust::{
    Buffer, Direction, Font, GlyphId, ShapeOptions, ShaperFont, Tag,
    font::glyph::outline::{DrawMemory, DrawOptions, PathSink},
};
use std::{cell::{OnceCell, RefCell}, collections::HashMap, ops::Range, rc::Rc};
use unicode_segmentation::UnicodeSegmentation;
use unicode_bidi::BidiInfo;
use unicode_linebreak::{BreakOpportunity, linebreaks};
use unicode_script::{Script, UnicodeScript};

/// Inter: Latin, Greek and Cyrillic. See `fonts/Inter-LICENSE.txt`.
pub const BUILT_IN: &[u8] = include_bytes!("../fonts/Inter.ttf");
/// Line height per em, rounded to a whole layout unit. It belongs to the face, not the font file, so changing
/// the font does not change the height of rows.
pub const LINE_HEIGHT: f32 = 1.4;
pub const DEFAULT_SIZE: f32 = 14.;

const MAX_DRAWN_SIZE: f32 = 512.;
/// Entries kept in each cache before it is emptied.
const CACHE: usize = 4096;
const CACHE_BYTES: usize = 8 * 1024 * 1024;
const MAX_FONT_BYTES: usize = 32 * 1024 * 1024;
const MAX_MASK_SIDE: u32 = 1024;
/// Absorbs rounding when a box was sized to fit exactly this text.
const SLACK: f32 = 0.01;

#[derive(Clone, Copy, PartialEq, Debug)]
pub struct Style {
    pub size: f32,
    /// 100 (thin) to 900 (black). A font gives the nearest it has.
    pub weight: u16,
    /// Slants the upright letters. The width does not change.
    pub italic: bool,
    /// Font to try first, from `find`. The others fill in missing characters.
    pub font: u32,
}

/// A glyph placed on a line. Lengths are in the unit of the style's size.
#[repr(C)]
#[derive(Clone, Copy, PartialEq, Debug)]
pub struct Glyph {
    /// Font index in the top byte, glyph index below. Pass it to `draw`.
    pub id: u32,
    /// Byte offset of its characters in the text.
    pub cluster: u32,
    pub x_offset: f32,
    /// Downwards.
    pub y_offset: f32,
    pub advance: f32,
}

/// Byte range and width of one line, without the space it was broken at.
#[repr(C)]
#[derive(Clone, Copy, PartialEq, Debug)]
pub struct Line {
    pub start: usize,
    pub end: usize,
    pub width: f32,
}

/// Coverage of one glyph, one byte per pixel.
pub struct Image {
    pub width: u32,
    pub height: u32,
    /// From the pen position to the left edge, and from the baseline up to the top edge.
    pub left: i32,
    pub top: i32,
    pub pixels: Vec<u8>,
    /// For a letter in color, the pixels to the em. It then has four bytes per
    /// pixel, red, green, blue and opacity, and all else is in its own pixels:
    /// make it larger or smaller for the size.
    pub color: Option<f32>,
}

struct Face {
    name: String,
    font: Font,
    /// Made when first used, in steps of 50.
    weights: RefCell<Vec<(u16, Rc<Font>)>>,
    /// Per em, positive.
    ascent: f32,
    descent: f32,
    units: f32,
    x_height: Option<f32>,
    scale: f32,
    /// It has pictures for its letters.
    color: bool,
}

pub const NORMAL: u16 = 400;
/// How far a slanted letter leans per unit of height: 12 degrees.
const SLANT: f32 = 0.2126;

/// In steps, so that an animated weight cannot fill the caches.
fn step(weight: u16) -> u16 {
    (weight.clamp(100, 900) + 25) / 50 * 50
}

impl Face {
    fn at(&self, weight: u16) -> Rc<Font> {
        let weight = step(weight);
        let mut made = self.weights.borrow_mut();
        if let Some((_, font)) = made.iter().find(|(w, _)| *w == weight) {
            return font.clone();
        }
        let font = Rc::new(self.font.instance_builder().variations([(Tag::new(b"wght"), f32::from(weight))]).build());
        made.push((weight, font.clone()));
        font
    }
}

/// Text between two possible line breaks, trailing space included.
struct Piece {
    end: usize,
    clusters: Range<usize>,
    width: f32,
    /// `end` and `width` without trailing space.
    ink_end: usize,
    ink_width: f32,
    /// A line must end here.
    forced: bool,
}

/// A text measured once. Widths are per em.
pub struct Prepared {
    pieces: Vec<Piece>,
    /// Retain visual order too. The same shaped line is used to paint, wrap,
    /// hit-test and place the IME, even at different display scales.
    glyphs: Vec<Glyph>,
    width: f32,
    spans: OnceCell<Vec<Span>>,
    /// Start byte and width of each unbreakable cluster, in text order.
    clusters: Vec<(usize, f32)>,
}

impl Prepared {
    /// Breaks into lines no wider than `max_width`. No font work happens here.
    pub fn wrap(&self, size: f32, max_width: f32) -> Vec<Line> {
        let limit = (max_width + SLACK) / size;
        let mut lines = Vec::new();
        let (mut start, mut width) = (0, 0.);
        // The line so far, without trailing space.
        let mut ink: Option<(usize, f32)> = None;
        let line = |start, (end, width): (usize, f32)| Line { start, end, width: width * size };
        for piece in &self.pieces {
            let piece_start = self.clusters.get(piece.clusters.start).map_or(piece.end, |c| c.0);
            if let Some(end) = ink
                && width + piece.ink_width > limit
            {
                lines.push(line(start, end));
                (start, width, ink) = (piece_start, 0., None);
            }
            if ink.is_none() && piece.ink_width > limit {
                // One word wider than the line: break between clusters.
                for &(at, advance) in &self.clusters[piece.clusters.clone()] {
                    if at >= piece.ink_end {
                        break;
                    }
                    if at > start && width + advance > limit {
                        lines.push(line(start, (at, width)));
                        (start, width) = (at, 0.);
                    }
                    width += advance;
                }
                ink = Some((piece.ink_end, width));
                width += piece.width - piece.ink_width;
            } else {
                ink = Some((piece.ink_end, width + piece.ink_width));
                width += piece.width;
            }
            if piece.forced {
                lines.push(line(start, ink.take().unwrap_or((start, 0.))));
                (start, width) = (piece.end, 0.);
            }
        }
        if let Some(end) = ink {
            lines.push(line(start, end));
        }
        if lines.is_empty() || self.pieces.last().is_some_and(|p| p.forced) {
            lines.push(line(start, (start, 0.)));
        }
        lines
    }

    /// Width per em on one line, trailing space included.
    pub fn width(&self) -> f32 {
        self.width
    }
}

#[derive(PartialEq, Eq, Hash)]
struct DrawKey {
    id: u32,
    size: u32,
    weight: u16,
    italic: bool,
    quarter: u8,
}

/// End of one styled segment in UTF-8 bytes. A segment boundary resets
/// kerning, just as it does when the painter changes weight or ink.
#[repr(C)]
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub struct WeightRun {
    pub end: usize,
    /// The weight in the low 16 bits. Bit 16 is set for italic.
    pub look: u32,
}

#[derive(PartialEq, Eq, Hash)]
struct LayoutStyle {
    font: u32,
    weight: u16,
    runs: Box<[WeightRun]>,
}

#[derive(Default)]
struct LayoutCache {
    entries: HashMap<LayoutStyle, HashMap<Box<str>, Rc<Prepared>>>,
    count: usize,
    bytes: usize,
}

pub struct Engine {
    fonts: Vec<Face>,
    /// By weight and first font.
    prepared: RefCell<LayoutCache>,
    drawn_bytes: usize,
    drawn: HashMap<DrawKey, Rc<Image>>,
}

impl Default for Engine {
    fn default() -> Self {
        Self::new()
    }
}

impl Engine {
    /// Starts with the built-in font.
    pub fn new() -> Self {
        let mut engine = Self { fonts: vec![], prepared: RefCell::default(), drawn_bytes: 0, drawn: HashMap::new() };
        engine.add_font("Inter", BUILT_IN.to_vec()).expect("the built-in font is valid");
        engine
    }

    /// Adds a font under a family name. It also fills in characters that the
    /// earlier fonts lack.
    pub fn add_font(&mut self, name: &str, data: Vec<u8>) -> Result<(), String> {
        if self.fonts.len() >= 255 {
            return Err("too many fonts".into());
        }
        if data.len() > MAX_FONT_BYTES {
            return Err("font exceeds 32 MiB".into());
        }
        let font = Font::new(data, 0).ok_or("not a font")?;
        let color = !font.bitmap_strikes().is_empty() && font.outline_glyphs().is_empty();
        if font.units_per_em() == 0 || (font.outline_glyphs().is_empty() && !color) {
            return Err("the font has no outlines".into());
        }
        let units = f32::from(font.units_per_em());
        let (ascent, descent) = font.metrics().hhea_line.map_or((0.8, 0.2), |l| {
            (l.ascender.to_f32() / units, -l.descender.to_f32() / units)
        });
        // The fallback of last resort and reference for user substitutions
        // is Inter. Use the same adjustment in layout and rasterization.
        // Keep the design em for fonts without a meaningful Latin x-height.
        let x_height = font.metrics().x_height.map(|v| v.to_f32() / units)
            .filter(|v| (0.25..=0.9).contains(v));
        let scale = self.fonts.first().and_then(|f| f.x_height)
            .zip(x_height).map_or(1., |(reference, actual)| (reference / actual).clamp(0.75, 1.5));
        self.fonts.push(Face { name: name.into(), font, weights: RefCell::default(), ascent, descent, units, x_height, scale, color });
        *self.prepared.get_mut() = LayoutCache::default();
        Ok(())
    }

    /// The first font added under this name, ignoring case.
    pub fn find(&self, name: &str) -> Option<u32> {
        self.fonts.iter().position(|f| f.name.eq_ignore_ascii_case(name)).map(|i| i as u32)
    }

    pub fn line_height(&self, size: f32) -> f32 {
        (size * LINE_HEIGHT).round().max(1.)
    }

    /// From the top of a line to its baseline.
    pub fn baseline(&self, size: f32, font: u32) -> f32 {
        let font = self.fonts.get(font as usize).unwrap_or(&self.fonts[0]);
        (self.line_height(size) + (font.ascent - font.descent).clamp(0., 1.5) * font.scale * size) / 2.
    }

    /// Splits text into runs of one direction, script and font.
    fn runs(&self, text: &str, bidi: &BidiInfo, first: u32) -> Vec<(Range<usize>, u8, Script, usize)> {
        let charmaps: Vec<_> = self.fonts.iter().map(|f| f.font.charmap()).collect();
        let mut runs: Vec<(Range<usize>, u8, Script, usize)> = Vec::new();
        for (at, ch) in text.char_indices() {
            let (level, end) = (bidi.levels[at].number(), at + ch.len_utf8());
            let script = ch.script();
            let shared = matches!(script, Script::Common | Script::Inherited);
            let has = |i: usize| charmaps.get(i).is_some_and(|c| c.map_unicode(ch).is_some());
            let first = first as usize;
            // U+FE0F after a character asks for its picture, and U+FE0E for a plain letter.
            let picture = ch as u32 > 0xff && match text[end..].chars().next() {
                Some('\u{fe0f}') => true,
                Some('\u{fe0e}') => false,
                _ => color::emoji(ch),
            };
            let colored = if picture { (0..charmaps.len()).find(|&i| self.fonts[i].color && has(i)) } else { None };
            let find = || if let Some(i) = colored { Some(i) } else if has(first) { Some(first) } else { (0..charmaps.len()).find(|&i| has(i)) };
            if let Some((range, l, s, font)) = runs.last_mut()
                && *l == level
                && (shared || *s == script || matches!(*s, Script::Common | Script::Inherited))
                && (script == Script::Inherited || ch.is_control() || find().unwrap_or(0) == *font)
            {
                range.end = end;
                if !shared {
                    *s = script;
                }
                continue;
            }
            runs.push((at..end, level, script, find().unwrap_or(0)));
        }
        runs
    }

    /// Shapes one run. Glyphs come out in visual order, per em.
    fn shape_run(&self, text: &str, run: &(Range<usize>, u8, Script, usize), weight: u16, out: &mut Vec<Glyph>) {
        let (range, level, _, index) = run;
        let face = &self.fonts[*index];
        let mut buffer = Buffer::new();
        buffer.push_str(&text[range.clone()]);
        buffer.set_direction(if level % 2 == 1 { Direction::RightToLeft } else { Direction::LeftToRight });
        buffer.guess_segment_properties();
        if harfrust::shape(&ShaperFont::new(&face.at(weight)), &mut buffer, ShapeOptions::new()).is_err() {
            return;
        }
        for (info, at) in buffer.glyph_infos().iter().zip(buffer.glyph_positions()) {
            out.push(Glyph {
                id: (*index as u32) << 24 | (info.glyph_id & 0xff_ffff),
                cluster: range.start as u32 + info.cluster,
                x_offset: at.x_offset as f32 / face.units * face.scale,
                y_offset: -at.y_offset as f32 / face.units * face.scale,
                advance: at.x_advance as f32 / face.units * face.scale,
            });
        }
    }

    pub fn prepare(&self, text: &str, weight: u16, font: u32) -> Rc<Prepared> {
        self.prepare_runs(text, weight, font, &[])
    }

    /// The painter emits one run at a time. Measure those exact runs, then
    /// derive break opportunities over the whole Unicode paragraph. This
    /// avoids accidental breaks at color/weight boundaries within a word.
    pub fn prepare_runs(&self, text: &str, weight: u16, font: u32, runs: &[WeightRun]) -> Rc<Prepared> {
        let font = if (font as usize) < self.fonts.len() { font } else { 0 };
        if !runs.is_empty() {
            let mut start = 0;
            for r in runs {
                if r.end < start || !text.is_char_boundary(r.end) {
                    return self.prepare(text, weight, font);
                }
                start = r.end;
            }
            if start != text.len() {
                return self.prepare(text, weight, font);
            }
        }
        let key = LayoutStyle { font, weight: step(weight), runs: runs.into() };
        if let Some(found) = self.prepared.borrow().entries.get(&key).and_then(|c| c.get(text)) {
            return found.clone();
        }
        let mut glyphs = Vec::new();
        if runs.is_empty() {
            let bidi = BidiInfo::new(text, None);
            let runs = self.runs(text, &bidi, font);
            let levels: Vec<_> = runs.iter().map(|r| bidi.levels[r.0.start]).collect();
            for i in BidiInfo::reorder_visual(&levels) {
                self.shape_run(text, &runs[i], weight, &mut glyphs);
            }
        } else {
            let mut start = 0;
            for r in runs {
                let segment = self.prepare(&text[start..r.end], r.look as u16, font);
                glyphs.extend(segment.glyphs.iter().map(|g| Glyph { cluster: g.cluster + start as u32, ..*g }));
                start = r.end;
            }
        }
        let mut advances: Vec<_> = glyphs.iter().map(|g| (g.cluster as usize, g.advance)).collect();
        advances.sort_by_key(|g| g.0);
        // A ligature may span graphemes and a grapheme may span glyphs.
        // Emergency wrapping must respect both kinds of boundary.
        let mut graphemes = text.grapheme_indices(true).peekable();
        let mut at = 0;
        let mut clusters: Vec<(usize, f32)> = Vec::new();
        for (byte, mut advance) in advances {
            while let Some((start, _)) = graphemes.next_if(|&(start, _)| start <= byte) {
                at = start;
            }
            if text[at..].starts_with(['\n', '\r', '\u{b}', '\u{c}', '\u{85}', '\u{2028}', '\u{2029}']) {
                advance = 0.;
            }
            match clusters.last_mut() {
                Some(last) if last.0 == at => last.1 += advance,
                _ => clusters.push((at, advance)),
            }
        }
        let mut pieces = Vec::new();
        let (mut start, mut first) = (0, 0);
        for (end, kind) in linebreaks(text) {
            let ink_end = start + text[start..end].trim_end().len();
            let last = first + clusters[first..].partition_point(|c| c.0 < end);
            if kind != BreakOpportunity::Mandatory && end != text.len() && !clusters.get(last).is_some_and(|c| c.0 == end) {
                continue;
            }
            let sum = |to: usize| clusters[first..last].iter().filter(|c| c.0 < to).map(|c| c.1).sum();
            let forced = kind == BreakOpportunity::Mandatory
                && (end < text.len() || text.ends_with(['\n', '\r', '\u{b}', '\u{c}', '\u{85}', '\u{2028}', '\u{2029}']));
            pieces.push(Piece { end, clusters: first..last, width: sum(end), ink_end, ink_width: sum(ink_end), forced });
            (start, first) = (end, last);
        }
        let width = pieces.iter().map(|p| p.width).sum();
        let bytes = text.len() + size_of_val(runs) + pieces.capacity() * size_of::<Piece>()
            + clusters.capacity() * size_of::<(usize, f32)>() + glyphs.capacity() * size_of::<Glyph>()
            + text.chars().count() * size_of::<Span>();
        let prepared = Rc::new(Prepared { pieces, glyphs, width, clusters, spans: OnceCell::new() });
        if bytes <= CACHE_BYTES {
            let mut cache = self.prepared.borrow_mut();
            if cache.count >= CACHE || cache.bytes + bytes > CACHE_BYTES {
                *cache = LayoutCache::default();
            }
            cache.entries.entry(key).or_default().insert(text.into(), prepared.clone());
            cache.count += 1;
            cache.bytes += bytes;
        }
        prepared
    }

    pub fn measure(&mut self, text: &str, style: Style) -> f32 {
        self.prepare(text, style.weight, style.font).width() * style.size
    }

    pub fn wrap(&mut self, text: &str, style: Style, max_width: f32) -> Vec<Line> {
        self.prepare(text, style.weight, style.font).wrap(style.size, max_width)
    }

    /// Glyphs of one line, left to right.
    pub fn shape(&self, text: &str, style: Style) -> Vec<Glyph> {
        let mut glyphs = self.prepare(text, style.weight, style.font).glyphs.clone();
        for g in &mut glyphs {
            for v in [&mut g.x_offset, &mut g.y_offset, &mut g.advance] {
                *v *= style.size;
            }
        }
        glyphs
    }

    /// Draws a glyph `quarter` quarters of a pixel right of a whole pixel.
    /// The style's size is in pixels here.
    pub fn draw(&mut self, id: u32, style: Style, quarter: u8) -> Option<Rc<Image>> {
        let key = DrawKey { id, size: style.size.to_bits(), weight: step(style.weight), italic: style.italic, quarter };
        if let Some(found) = self.drawn.get(&key) {
            return Some(found.clone());
        }
        if !(0. ..=MAX_DRAWN_SIZE).contains(&style.size) {
            return None;
        }
        let face = self.fonts.get((id >> 24) as usize)?;
        if face.color {
            let (p, left, top, per_em) = color::letter(&face.font, GlyphId::new(id & 0xff_ffff), style.size.max(1.))?;
            return Some(Rc::new(Image { width: p.width, height: p.height, left: left.round() as i32, top: top.round() as i32, pixels: p.pixels, color: Some(per_em) }));
        }
        let font = face.at(style.weight);
        let outline = font.outline_glyphs().get(GlyphId::new(id & 0xff_ffff))?;
        let mut path = Path { commands: vec![], x: f32::from(quarter.min(3)) / 4., slant: if style.italic { SLANT } else { 0. } };
        outline.draw(&DrawOptions::new().with_ppem(Some(style.size * face.scale)), DrawMemory::Scratch, &mut path).ok()?;
        let mut mask = zeno::Mask::new(&path.commands[..]);
        let mut fits = false;
        mask.inspect(|_, w, h| fits = w <= MAX_MASK_SIDE && h <= MAX_MASK_SIDE);
        if !fits {
            return None;
        }
        let (pixels, at) = mask.render();
        let image = Rc::new(Image { width: at.width, height: at.height, left: at.left, top: -at.top, pixels, color: None });
        if self.drawn.len() >= CACHE || self.drawn_bytes + image.pixels.len() > CACHE_BYTES {
            self.drawn.clear();
            self.drawn_bytes = 0;
        }
        self.drawn_bytes += image.pixels.len();
        self.drawn.insert(key, image.clone());
        Some(image)
    }
}

/// Collects an outline with y pointing down.
struct Path {
    commands: Vec<zeno::Command>,
    x: f32,
    slant: f32,
}

impl Path {
    fn at(&self, x: f32, y: f32) -> zeno::Vector {
        zeno::Vector::new(x + self.x + y * self.slant, -y)
    }
}

impl PathSink for Path {
    fn move_to(&mut self, x: f32, y: f32) {
        self.commands.push(zeno::Command::MoveTo(self.at(x, y)));
    }
    fn line_to(&mut self, x: f32, y: f32) {
        self.commands.push(zeno::Command::LineTo(self.at(x, y)));
    }
    fn quad_to(&mut self, cx: f32, cy: f32, x: f32, y: f32) {
        self.commands.push(zeno::Command::QuadTo(self.at(cx, cy), self.at(x, y)));
    }
    fn curve_to(&mut self, ax: f32, ay: f32, bx: f32, by: f32, x: f32, y: f32) {
        self.commands.push(zeno::Command::CurveTo(self.at(ax, ay), self.at(bx, by), self.at(x, y)));
    }
    fn close(&mut self) {
        self.commands.push(zeno::Command::Close);
    }
}

#[cfg(test)]
mod tests;
