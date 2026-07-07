// font.zig — generated from ../../src/viewer/native/font.ts by
// zig/tools/gen_font.mjs. DO NOT EDIT BY HAND.
//
// To regenerate after font.ts changes (and update CHARS in the
// generator if new glyphs were added):
//
//   npx tsx zig/tools/gen_font.mjs > zig/src/viewer/font.zig
//
// 5×7 ASCII-art bitmap font, 6×12 px glyph cell at scale 1 (5×7 ink
// + 1px advance gap + leading). Integer scaling for larger sizes keeps
// text measurement pure computation, deterministic across platforms —
// the same property src/viewer/native/font.ts documents.

const std = @import("std");

pub const GLYPH_W: u32 = 5;
pub const GLYPH_H: u32 = 7;
pub const ADVANCE: f32 = 6;
pub const LINE_HEIGHT: f32 = 12;
pub const ASCENT_PAD: f32 = 2;
pub const BASE_SIZE: f32 = 12;

/// Integer scale factor for a requested font size in px.
pub fn scaleFor(size: ?f32) f32 {
    const s = size orelse 0;
    if (s <= 0) return 1;
    return @max(1, @round(s / BASE_SIZE));
}

fn charLen(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

/// Measured advance width of a string in px at the given scale.
pub fn textWidth(text: []const u8, scale: f32) f32 {
    return @as(f32, @floatFromInt(charLen(text))) * ADVANCE * scale;
}

pub const Rows = [7][]const u8;

const FALLBACK: Rows = Rows{ "XXXXX", "X...X", "X...X", "X...X", "X...X", "X...X", "XXXXX" };

const GLYPHS = std.StaticStringMap(Rows).initComptime(.{
    .{ " ", Rows{ ".....", ".....", ".....", ".....", ".....", ".....", "....." } },
    .{ "!", Rows{ "..X..", "..X..", "..X..", "..X..", "..X..", ".....", "..X.." } },
    .{ "\"", Rows{ ".X.X.", ".X.X.", ".....", ".....", ".....", ".....", "....." } },
    .{ "#", Rows{ ".X.X.", ".X.X.", "XXXXX", ".X.X.", "XXXXX", ".X.X.", ".X.X." } },
    .{ "$", Rows{ "..X..", ".XXXX", "X.X..", ".XXX.", "..X.X", "XXXX.", "..X.." } },
    .{ "%", Rows{ "XX..X", "XX..X", "...X.", "..X..", ".X...", "X..XX", "X..XX" } },
    .{ "&", Rows{ ".XX..", "X..X.", "X.X..", ".X...", "X.X.X", "X..X.", ".XX.X" } },
    .{ "'", Rows{ "..X..", "..X..", ".....", ".....", ".....", ".....", "....." } },
    .{ "(", Rows{ "...X.", "..X..", ".X...", ".X...", ".X...", "..X..", "...X." } },
    .{ ")", Rows{ ".X...", "..X..", "...X.", "...X.", "...X.", "..X..", ".X..." } },
    .{ "*", Rows{ ".....", "..X..", "X.X.X", ".XXX.", "X.X.X", "..X..", "....." } },
    .{ "+", Rows{ ".....", "..X..", "..X..", "XXXXX", "..X..", "..X..", "....." } },
    .{ ",", Rows{ ".....", ".....", ".....", ".....", "..XX.", "..X..", ".X..." } },
    .{ "-", Rows{ ".....", ".....", ".....", ".XXX.", ".....", ".....", "....." } },
    .{ ".", Rows{ ".....", ".....", ".....", ".....", ".....", ".XX..", ".XX.." } },
    .{ "/", Rows{ "....X", "....X", "...X.", "..X..", ".X...", "X....", "X...." } },
    .{ "0", Rows{ ".XXX.", "X...X", "X..XX", "X.X.X", "XX..X", "X...X", ".XXX." } },
    .{ "1", Rows{ "..X..", ".XX..", "..X..", "..X..", "..X..", "..X..", ".XXX." } },
    .{ "2", Rows{ ".XXX.", "X...X", "....X", "...X.", "..X..", ".X...", "XXXXX" } },
    .{ "3", Rows{ "XXXXX", "...X.", "..X..", "...X.", "....X", "X...X", ".XXX." } },
    .{ "4", Rows{ "...X.", "..XX.", ".X.X.", "X..X.", "XXXXX", "...X.", "...X." } },
    .{ "5", Rows{ "XXXXX", "X....", "XXXX.", "....X", "....X", "X...X", ".XXX." } },
    .{ "6", Rows{ "..XX.", ".X...", "X....", "XXXX.", "X...X", "X...X", ".XXX." } },
    .{ "7", Rows{ "XXXXX", "....X", "...X.", "..X..", "..X..", "..X..", "..X.." } },
    .{ "8", Rows{ ".XXX.", "X...X", "X...X", ".XXX.", "X...X", "X...X", ".XXX." } },
    .{ "9", Rows{ ".XXX.", "X...X", "X...X", ".XXXX", "....X", "...X.", ".XX.." } },
    .{ ":", Rows{ ".....", ".XX..", ".XX..", ".....", ".XX..", ".XX..", "....." } },
    .{ ";", Rows{ ".....", ".XX..", ".XX..", ".....", ".XX..", ".X...", "X...." } },
    .{ "<", Rows{ "...X.", "..X..", ".X...", "X....", ".X...", "..X..", "...X." } },
    .{ "=", Rows{ ".....", ".....", "XXXXX", ".....", "XXXXX", ".....", "....." } },
    .{ ">", Rows{ ".X...", "..X..", "...X.", "....X", "...X.", "..X..", ".X..." } },
    .{ "?", Rows{ ".XXX.", "X...X", "....X", "...X.", "..X..", ".....", "..X.." } },
    .{ "@", Rows{ ".XXX.", "X...X", "....X", ".XX.X", "X.X.X", "X.X.X", ".XXX." } },
    .{ "A", Rows{ ".XXX.", "X...X", "X...X", "XXXXX", "X...X", "X...X", "X...X" } },
    .{ "B", Rows{ "XXXX.", "X...X", "X...X", "XXXX.", "X...X", "X...X", "XXXX." } },
    .{ "C", Rows{ ".XXX.", "X...X", "X....", "X....", "X....", "X...X", ".XXX." } },
    .{ "D", Rows{ "XXXX.", "X...X", "X...X", "X...X", "X...X", "X...X", "XXXX." } },
    .{ "E", Rows{ "XXXXX", "X....", "X....", "XXXX.", "X....", "X....", "XXXXX" } },
    .{ "F", Rows{ "XXXXX", "X....", "X....", "XXXX.", "X....", "X....", "X...." } },
    .{ "G", Rows{ ".XXX.", "X...X", "X....", "X.XXX", "X...X", "X...X", ".XXXX" } },
    .{ "H", Rows{ "X...X", "X...X", "X...X", "XXXXX", "X...X", "X...X", "X...X" } },
    .{ "I", Rows{ ".XXX.", "..X..", "..X..", "..X..", "..X..", "..X..", ".XXX." } },
    .{ "J", Rows{ "..XXX", "...X.", "...X.", "...X.", "...X.", "X..X.", ".XX.." } },
    .{ "K", Rows{ "X...X", "X..X.", "X.X..", "XX...", "X.X..", "X..X.", "X...X" } },
    .{ "L", Rows{ "X....", "X....", "X....", "X....", "X....", "X....", "XXXXX" } },
    .{ "M", Rows{ "X...X", "XX.XX", "X.X.X", "X.X.X", "X...X", "X...X", "X...X" } },
    .{ "N", Rows{ "X...X", "XX..X", "X.X.X", "X..XX", "X...X", "X...X", "X...X" } },
    .{ "O", Rows{ ".XXX.", "X...X", "X...X", "X...X", "X...X", "X...X", ".XXX." } },
    .{ "P", Rows{ "XXXX.", "X...X", "X...X", "XXXX.", "X....", "X....", "X...." } },
    .{ "Q", Rows{ ".XXX.", "X...X", "X...X", "X...X", "X.X.X", "X..X.", ".XX.X" } },
    .{ "R", Rows{ "XXXX.", "X...X", "X...X", "XXXX.", "X.X..", "X..X.", "X...X" } },
    .{ "S", Rows{ ".XXXX", "X....", "X....", ".XXX.", "....X", "....X", "XXXX." } },
    .{ "T", Rows{ "XXXXX", "..X..", "..X..", "..X..", "..X..", "..X..", "..X.." } },
    .{ "U", Rows{ "X...X", "X...X", "X...X", "X...X", "X...X", "X...X", ".XXX." } },
    .{ "V", Rows{ "X...X", "X...X", "X...X", "X...X", ".X.X.", ".X.X.", "..X.." } },
    .{ "W", Rows{ "X...X", "X...X", "X...X", "X.X.X", "X.X.X", "XX.XX", "X...X" } },
    .{ "X", Rows{ "X...X", "X...X", ".X.X.", "..X..", ".X.X.", "X...X", "X...X" } },
    .{ "Y", Rows{ "X...X", "X...X", ".X.X.", "..X..", "..X..", "..X..", "..X.." } },
    .{ "Z", Rows{ "XXXXX", "....X", "...X.", "..X..", ".X...", "X....", "XXXXX" } },
    .{ "[", Rows{ ".XXX.", ".X...", ".X...", ".X...", ".X...", ".X...", ".XXX." } },
    .{ "\\", Rows{ "X....", "X....", ".X...", "..X..", "...X.", "....X", "....X" } },
    .{ "]", Rows{ ".XXX.", "...X.", "...X.", "...X.", "...X.", "...X.", ".XXX." } },
    .{ "^", Rows{ "..X..", ".X.X.", "X...X", ".....", ".....", ".....", "....." } },
    .{ "_", Rows{ ".....", ".....", ".....", ".....", ".....", ".....", "XXXXX" } },
    .{ "`", Rows{ ".X...", "..X..", ".....", ".....", ".....", ".....", "....." } },
    .{ "a", Rows{ ".....", ".....", ".XXX.", "....X", ".XXXX", "X...X", ".XXXX" } },
    .{ "b", Rows{ "X....", "X....", "XXXX.", "X...X", "X...X", "X...X", "XXXX." } },
    .{ "c", Rows{ ".....", ".....", ".XXX.", "X....", "X....", "X...X", ".XXX." } },
    .{ "d", Rows{ "....X", "....X", ".XXXX", "X...X", "X...X", "X...X", ".XXXX" } },
    .{ "e", Rows{ ".....", ".....", ".XXX.", "X...X", "XXXXX", "X....", ".XXX." } },
    .{ "f", Rows{ "..XX.", ".X..X", ".X...", "XXX..", ".X...", ".X...", ".X..." } },
    .{ "g", Rows{ ".....", ".XXXX", "X...X", "X...X", ".XXXX", "....X", ".XXX." } },
    .{ "h", Rows{ "X....", "X....", "XXXX.", "X...X", "X...X", "X...X", "X...X" } },
    .{ "i", Rows{ "..X..", ".....", ".XX..", "..X..", "..X..", "..X..", ".XXX." } },
    .{ "j", Rows{ "...X.", ".....", "..XX.", "...X.", "...X.", "X..X.", ".XX.." } },
    .{ "k", Rows{ "X....", "X....", "X..X.", "X.X..", "XX...", "X.X..", "X..X." } },
    .{ "l", Rows{ ".XX..", "..X..", "..X..", "..X..", "..X..", "..X..", ".XXX." } },
    .{ "m", Rows{ ".....", ".....", "XX.X.", "X.X.X", "X.X.X", "X.X.X", "X.X.X" } },
    .{ "n", Rows{ ".....", ".....", "XXXX.", "X...X", "X...X", "X...X", "X...X" } },
    .{ "o", Rows{ ".....", ".....", ".XXX.", "X...X", "X...X", "X...X", ".XXX." } },
    .{ "p", Rows{ ".....", "XXXX.", "X...X", "X...X", "XXXX.", "X....", "X...." } },
    .{ "q", Rows{ ".....", ".XXXX", "X...X", "X...X", ".XXXX", "....X", "....X" } },
    .{ "r", Rows{ ".....", ".....", "X.XX.", "XX..X", "X....", "X....", "X...." } },
    .{ "s", Rows{ ".....", ".....", ".XXXX", "X....", ".XXX.", "....X", "XXXX." } },
    .{ "t", Rows{ ".X...", ".X...", "XXX..", ".X...", ".X...", ".X..X", "..XX." } },
    .{ "u", Rows{ ".....", ".....", "X...X", "X...X", "X...X", "X..XX", ".XX.X" } },
    .{ "v", Rows{ ".....", ".....", "X...X", "X...X", "X...X", ".X.X.", "..X.." } },
    .{ "w", Rows{ ".....", ".....", "X...X", "X...X", "X.X.X", "X.X.X", ".X.X." } },
    .{ "x", Rows{ ".....", ".....", "X...X", ".X.X.", "..X..", ".X.X.", "X...X" } },
    .{ "y", Rows{ ".....", ".....", "X...X", "X...X", ".XXXX", "....X", ".XXX." } },
    .{ "z", Rows{ ".....", ".....", "XXXXX", "...X.", "..X..", ".X...", "XXXXX" } },
    .{ "{", Rows{ "...XX", "..X..", "..X..", ".X...", "..X..", "..X..", "...XX" } },
    .{ "|", Rows{ "..X..", "..X..", "..X..", "..X..", "..X..", "..X..", "..X.." } },
    .{ "}", Rows{ "XX...", "..X..", "..X..", "...X.", "..X..", "..X..", "XX..." } },
    .{ "~", Rows{ ".....", ".....", ".X...", "X.X.X", "...X.", ".....", "....." } },
    .{ "—", Rows{ ".....", ".....", ".....", "XXXXX", ".....", ".....", "....." } },
    .{ "–", Rows{ ".....", ".....", ".....", ".XXX.", ".....", ".....", "....." } },
    .{ "•", Rows{ ".....", ".....", ".XX..", "XXXX.", "XXXX.", ".XX..", "....." } },
    .{ "✖", Rows{ ".....", "X...X", ".X.X.", "..X..", ".X.X.", "X...X", "....." } },
    .{ "◌", Rows{ ".....", ".X.X.", "X...X", ".....", "X...X", ".X.X.", "....." } },
    .{ "●", Rows{ ".....", ".XXX.", "XXXXX", "XXXXX", "XXXXX", ".XXX.", "....." } },
    .{ "○", Rows{ ".....", ".XXX.", "X...X", "X...X", "X...X", ".XXX.", "....." } },
    .{ "─", Rows{ ".....", ".....", ".....", "XXXXX", ".....", ".....", "....." } },
    .{ "│", Rows{ "..X..", "..X..", "..X..", "..X..", "..X..", "..X..", "..X.." } },
    .{ "·", Rows{ ".....", ".....", ".....", ".XX..", ".XX..", ".....", "....." } },
    .{ "…", Rows{ ".....", ".....", ".....", ".....", ".....", "X.X.X", "X.X.X" } },
    .{ "→", Rows{ ".....", "..X..", "...X.", "XXXXX", "...X.", "..X..", "....." } },
    .{ "←", Rows{ ".....", "..X..", ".X...", "XXXXX", ".X...", "..X..", "....." } },
    .{ "↑", Rows{ "..X..", ".XXX.", "X.X.X", "..X..", "..X..", "..X..", "....." } },
    .{ "↓", Rows{ ".....", "..X..", "..X..", "..X..", "X.X.X", ".XXX.", "..X.." } },
    .{ "✓", Rows{ ".....", "....X", "....X", "...X.", "X.X..", "XX...", ".X..." } },
    .{ "✗", Rows{ ".....", "X...X", ".X.X.", "..X..", ".X.X.", "X...X", "....." } },
    .{ "▲", Rows{ ".....", "..X..", "..X..", ".XXX.", ".XXX.", "XXXXX", "....." } },
    .{ "▼", Rows{ ".....", "XXXXX", ".XXX.", ".XXX.", "..X..", "..X..", "....." } },
});

const DESCENDER_SET = std.StaticStringMap(void).initComptime(.{
    .{ "g", {} },
    .{ "j", {} },
    .{ "p", {} },
    .{ "q", {} },
    .{ "y", {} },
});

/// Bitmap rows for a character: GLYPH_H strings of GLYPH_W where
/// 'X' is on. `ch` is one UTF-8-encoded codepoint's byte slice.
pub fn glyph(ch: []const u8) Rows {
    return GLYPHS.get(ch) orelse FALLBACK;
}

/// Whether the font has real coverage for a character.
pub fn hasGlyph(ch: []const u8) bool {
    return GLYPHS.has(ch);
}

/// Lowercase letters whose tails should drop below the baseline.
pub fn isDescender(ch: []const u8) bool {
    return DESCENDER_SET.has(ch);
}

// ── Tests ──────────────────────────────────────────────────────────

const testing = std.testing;

test "glyph lookup returns real ink for a known character" {
    const rows = glyph("A");
    try testing.expectEqualStrings("XXXXX", rows[3]);
}

test "glyph lookup falls back for an unknown character" {
    try testing.expect(!hasGlyph("\u{1F600}"));
    const rows = glyph("\u{1F600}");
    try testing.expectEqualStrings("XXXXX", rows[0]);
}

test "descenders drop below the baseline" {
    try testing.expect(isDescender("g"));
    try testing.expect(isDescender("p"));
    try testing.expect(!isDescender("a"));
}

test "scaleFor rounds to the nearest integer scale" {
    try testing.expectEqual(@as(f32, 1), scaleFor(null));
    try testing.expectEqual(@as(f32, 1), scaleFor(12));
    try testing.expectEqual(@as(f32, 2), scaleFor(24));
    try testing.expectEqual(@as(f32, 1), scaleFor(-5));
}

test "textWidth counts codepoints, not bytes" {
    try testing.expectEqual(@as(f32, 5 * ADVANCE), textWidth("hello", 1));
    try testing.expectEqual(@as(f32, 2 * ADVANCE), textWidth("—•", 1)); // multi-byte UTF-8
}

