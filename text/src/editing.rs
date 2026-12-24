//! Caret positions are measured on the shaped line. Measuring prefixes
//! independently would lose kerning, ligatures and bidirectional ordering.
use super::{BidiInfo, Engine, Glyph, Style};
use unicode_segmentation::UnicodeSegmentation;

/// One extended grapheme in logical order. Offsets are UTF-8 bytes. The
/// leading edge is to the right of the trailing edge for RTL text.
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct Span {
    pub start: usize,
    pub end: usize,
    pub leading: f32,
    pub trailing: f32,
    /// Start of the containing word segment, for double-click and Ctrl+Arrow.
    pub word: usize,
}

impl Engine {
    pub fn spans(&self, text: &str, style: Style) -> Vec<Span> {
        let prepared = self.prepare(text, style.weight, style.font);
        let mut spans = prepared.spans.get_or_init(|| positions(text, &prepared.glyphs)).clone();
        for s in &mut spans {
            s.leading *= style.size;
            s.trailing *= style.size;
        }
        spans
    }
}

fn positions(text: &str, glyphs: &[Glyph]) -> Vec<Span> {
        let mut words = text.split_word_bound_indices().peekable();
        let mut word = 0;
        let mut spans: Vec<_> = text
            .grapheme_indices(true)
            .map(|(start, s)| {
                while let Some((at, _)) = words.next_if(|&(at, _)| at <= start) {
                    word = at;
                }
                Span {
                    start,
                    end: start + s.len(),
                    leading: 0.,
                    trailing: 0.,
                    word,
                }
            })
            .collect();
        if spans.is_empty() {
            return spans;
        }
        let bidi = BidiInfo::new(text, None);
        let mut pen: f32 = 0.;
        // Multiple glyph clusters can form a single grapheme (e.g. when
        // fallback splits an emoji). Group by grapheme before distributing
        // ligatures across their constituent graphemes.
        let mut positions = vec![None; spans.len()];
        for g in glyphs {
            let index = spans
                .partition_point(|s| s.start <= g.cluster as usize)
                .saturating_sub(1);
            let (min, max) = positions[index].get_or_insert((pen, pen));
            *min = pen.min(*min);
            pen += g.advance;
            *max = pen.max(*max);
        }
        let mut end = spans.len();
        for i in (0..end).rev() {
            if let Some((mut a, mut b)) = positions[i] {
                if bidi.levels[spans[i].start].is_rtl() {
                    std::mem::swap(&mut a, &mut b);
                }
                let step = (b - a) / (end - i) as f32;
                for (j, s) in spans[i..end].iter_mut().enumerate() {
                    s.leading = a + step * j as f32;
                    s.trailing = a + step * (j + 1) as f32;
                }
                end = i;
            }
        }
        spans
}

#[cfg(test)]
mod tests {
    use super::*;

    const STYLE: Style = Style {
        size: 14.,
        weight: crate::NORMAL, italic: false,
        font: 0,
    };

    #[test]
    fn caret_stops_follow_graphemes_and_shaping() {
        let e = Engine::new();
        let text = "fi e\u{301} 👩‍💻 🇯🇵";
        let spans = e.spans(text, STYLE);
        assert_eq!(spans.len(), 8);
        assert_eq!(spans[1].word, 0);
        assert_eq!(spans[3].word, 3);
        assert_eq!(spans.last().unwrap().end, text.len());
        let width: f32 = e.shape(text, STYLE).iter().map(|g| g.advance).sum();
        assert!((spans.last().unwrap().trailing - width).abs() < 0.01);
        assert!(
            spans
                .windows(2)
                .all(|s| s[0].end == s[1].start && (s[0].trailing - s[1].leading).abs() < 0.01)
        );
    }

    #[test]
    fn opposite_directions_have_opposite_edges() {
        let spans = Engine::new().spans("aאב", STYLE);
        assert!(spans[0].leading < spans[0].trailing);
        assert!(spans[1].leading > spans[1].trailing);
        assert!(spans[1].leading > spans[2].leading);
    }
}
