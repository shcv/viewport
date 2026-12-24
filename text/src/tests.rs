use super::*;

const PLAIN: Style = Style { size: 14., weight: NORMAL, italic: false, font: 0 };
const TEXT: &str = "The exterior wall is 24' 0\" long, with lap siding and three double-hung windows facing the garden.";

fn words(engine: &mut Engine, text: &str, width: f32) -> Vec<String> {
    engine.wrap(text, PLAIN, width).iter().map(|l| text[l.start..l.end].to_string()).collect()
}

#[test]
fn lines_fit_and_lose_nothing() {
    let mut e = Engine::new();
    for width in [40., 73.5, 120., 300., 2000.] {
        let lines = e.wrap(TEXT, PLAIN, width);
        let mut at = 0;
        for l in &lines {
            assert!(TEXT[at..l.start].trim().is_empty(), "text lost before {l:?}");
            assert!(l.width <= width + 0.1, "{l:?} wider than {width}");
            at = l.end;
        }
        assert_eq!(at, TEXT.len());
    }
}

#[test]
fn a_box_sized_to_its_text_does_not_wrap() {
    let mut e = Engine::new();
    for size in [9., 11.3, 14., 27.] {
        let style = Style { size, weight: 700, italic: false, font: 0 };
        let width = e.measure(TEXT, style);
        assert_eq!(e.wrap(TEXT, style, width).len(), 1);
    }
}

#[test]
fn drawn_width_matches_measured_width() {
    let mut e = Engine::new();
    for weight in [400, 700] {
        let style = Style { size: 14., weight, italic: false, font: 0 };
        for l in e.wrap(TEXT, style, 150.) {
            let drawn: f32 = e.shape(&TEXT[l.start..l.end], style).iter().map(|g| g.advance).sum();
            assert!((drawn - l.width).abs() < 0.2, "{drawn} against {}", l.width);
        }
    }
}

#[test]
fn scale_does_not_move_line_breaks() {
    let mut e = Engine::new();
    let breaks = |e: &mut Engine, k: f32| -> Vec<_> {
        e.wrap(TEXT, Style { size: 14. * k, weight: NORMAL, italic: false, font: 0 }, 137. * k).iter().map(|l| l.start).collect()
    };
    let base = breaks(&mut e, 1.);
    for k in [1.25, 1.5, 2., 3.] {
        assert_eq!(breaks(&mut e, k), base);
    }
}

#[test]
fn hard_breaks_and_empty_lines() {
    let mut e = Engine::new();
    assert_eq!(words(&mut e, "a\n\nb", 500.), ["a", "", "b"]);
    assert_eq!(words(&mut e, "a\n", 500.), ["a", ""]);
    assert_eq!(words(&mut e, "a\r\nb", 500.), ["a", "b"]);
    assert_eq!(words(&mut e, "", 500.), [""]);
}

#[test]
fn long_words_break_between_characters() {
    let mut e = Engine::new();
    let lines = words(&mut e, "Ünbelievablylongword", 40.);
    assert!(lines.len() > 1);
    assert_eq!(lines.concat(), "Ünbelievablylongword");
    // Narrower than any character: one per line, never stuck.
    assert_eq!(words(&mut e, "abc", 0.), ["a", "b", "c"]);
}

#[test]
fn proportional_and_bold() {
    let mut e = Engine::new();
    assert!(e.measure("iiii", PLAIN) * 2. < e.measure("WWWW", PLAIN));
    assert!(e.measure(TEXT, PLAIN) < e.measure(TEXT, Style { size: 14., weight: 700, italic: false, font: 0 }));
}

#[test]
fn right_to_left_is_drawn_backwards() {
    let e = Engine::new();
    // The built-in font lacks Hebrew, but order does not depend on the glyphs.
    let clusters: Vec<_> = e.shape("ab שלום", PLAIN).iter().map(|g| g.cluster).collect();
    assert_eq!(clusters, [0, 1, 2, 9, 7, 5, 3]);
}

#[test]
fn draws_glyphs_on_the_baseline() {
    let mut e = Engine::new();
    let big = Style { size: 28., weight: NORMAL, italic: false, font: 0 };
    let h = e.shape("H", big)[0].id;
    let image = e.draw(h, big, 0).unwrap();
    assert_eq!(image.pixels.len(), (image.width * image.height) as usize);
    assert!(image.pixels.contains(&255));
    // An H stands on the baseline and is about 0.73 em tall.
    assert_eq!(image.top, image.height as i32);
    assert!((19..=22).contains(&image.height), "{}", image.height);
    let shifted = e.draw(h, big, 2).unwrap();
    assert!(shifted.pixels != image.pixels);
}

#[test]
fn damaged_fonts_never_panic() {
    let mut seed = 1u32;
    let mut next = || {
        seed ^= seed << 13;
        seed ^= seed >> 17;
        seed ^= seed << 5;
        seed as usize
    };
    for round in 0..200 {
        let mut data = BUILT_IN.to_vec();
        if round % 4 == 0 {
            data.truncate(next() % data.len());
        }
        for _ in 0..1 + round / 4 {
            if !data.is_empty() {
                // Headers and tables near the start matter most.
                let span = if round % 2 == 0 { data.len().min(4096) } else { data.len() };
                let at = next() % span;
                data[at] = next() as u8;
            }
        }
        let mut e = Engine::new();
        e.fonts.clear();
        if e.add_font("damaged", data).is_ok() {
            e.wrap("AVfi é", PLAIN, 20.);
            for g in e.shape("AVfi é", PLAIN) {
                e.draw(g.id, PLAIN, 1);
            }
        }
    }
}

#[test]
fn a_named_font_is_used_first() {
    let mut e = Engine::new();
    e.add_font("Second", BUILT_IN.to_vec()).unwrap();
    assert_eq!(e.find("second"), Some(1));
    assert_eq!(e.find("Third"), None);
    let second = Style { font: 1, ..PLAIN };
    assert!(e.shape("abc", second).iter().all(|g| g.id >> 24 == 1));
    assert!(e.shape("abc", PLAIN).iter().all(|g| g.id >> 24 == 0));
    // A number that was never given out falls back instead of failing.
    assert_eq!(e.wrap("abc", Style { font: 9, ..PLAIN }, 100.), e.wrap("abc", PLAIN, 100.));
}

#[test]
fn narrow_wrap_never_tears_apart_a_grapheme() {
    let mut engine = Engine::new();
    assert_eq!(words(&mut engine, "Ae\u{301}👩‍💻🇯🇵Z", 0.), ["A", "e\u{301}", "👩‍💻", "🇯🇵", "Z"]);
}

#[test]
fn rich_text_fits_at_its_actual_width_and_prepares_once() {
    let mut e = Engine::new();
    let runs = [WeightRun { end: 6, look: 400 }, WeightRun { end: 11, look: 700 }];
    let rich = e.prepare_runs("small label", NORMAL, 0, &runs);
    let width = e.measure("small ", PLAIN) + e.measure("label", Style { weight: 700, ..PLAIN });
    assert!((rich.width() * PLAIN.size - width).abs() < 0.01);
    assert_eq!(rich.wrap(PLAIN.size, width).len(), 1);
    assert_eq!(rich.wrap(PLAIN.size, width - 1.).len(), 2);
    assert!(Rc::ptr_eq(&rich, &e.prepare_runs("small label", NORMAL, 0, &runs)));
    assert!(!Rc::ptr_eq(&rich, &e.prepare("small label", 700, 0)));
}

#[test]
fn font_substitution_matches_x_height_in_measurement_and_ink() {
    let mut e = Engine::new();
    let mut replacement = BUILT_IN.to_vec();
    let record = replacement[12..].chunks_exact(16).find(|r| &r[..4] == b"OS/2").unwrap();
    let offset = u32::from_be_bytes(record[8..12].try_into().unwrap()) as usize + 86;
    let h = i16::from_be_bytes(replacement[offset..offset+2].try_into().unwrap());
    replacement[offset..offset+2].copy_from_slice(&(h * 4 / 5).to_be_bytes());
    e.add_font("smaller", replacement).unwrap();
    let original = Style { size: 40., ..PLAIN };
    let changed = Style { font: 1, ..original };
    let a = e.shape("x", original)[0];
    let b = e.shape("x", changed)[0];
    assert!((b.advance / a.advance - 1.25).abs() < 0.01);
    let ink1 = e.draw(a.id, original, 0).unwrap();
    let ink2 = e.draw(b.id, changed, 0).unwrap();
    assert!((ink2.height as f32 - 1.25 * ink1.height as f32).abs() < 1.5);
}

#[test]
fn weights_in_between_and_italics() {
    let mut e = Engine::new();
    let widths: Vec<f32> = [400, 500, 600, 700].map(|weight| e.measure(TEXT, Style { weight, ..PLAIN })).into();
    assert!(widths.is_sorted_by(|a, b| a < b), "{widths:?}");
    // The built-in font goes from 400 to 700.
    assert_eq!(e.measure(TEXT, Style { weight: 100, ..PLAIN }), widths[0]);
    let italic = Style { size: 40., italic: true, ..PLAIN };
    assert_eq!(e.measure(TEXT, italic), e.measure(TEXT, Style { italic: false, ..italic }));
    let id = e.shape("l", italic)[0].id;
    let (upright, slanted) = (e.draw(id, Style { italic: false, ..italic }, 0).unwrap(), e.draw(id, italic, 0).unwrap());
    assert!(slanted.width > upright.width + 4 && slanted.height == upright.height, "{}x{} {}x{}", slanted.width, slanted.height, upright.width, upright.height);
}
