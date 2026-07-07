#!/usr/bin/env npx tsx
/**
 * Generates zig/src/viewer/font.zig from ../../src/viewer/native/font.ts.
 *
 * The glyph bitmaps themselves come from actually calling the TS module's
 * `glyph()`/`hasGlyph()` functions (via tsx), so the ink data is guaranteed
 * byte-identical to the TS reference. The *character list* below is
 * maintained by hand: font.ts does not export its internal glyph map, so
 * this script can't enumerate "every defined character" — it can only look
 * up characters it already knows about. If font.ts gains new glyphs, add
 * the character to CHARS and re-run this script.
 *
 * Usage:
 *   npx tsx zig/tools/gen_font.mjs > zig/src/viewer/font.zig
 */
import {
  glyph,
  hasGlyph,
  DESCENDERS,
  GLYPH_W,
  GLYPH_H,
  ADVANCE,
  LINE_HEIGHT,
  ASCENT_PAD,
  BASE_SIZE,
} from '../../src/viewer/native/font.ts';

const CHARS = [
  ' ', '!', '"', '#', '$', '%', '&', "'", '(', ')', '*', '+', ',', '-', '.', '/',
  '0', '1', '2', '3', '4', '5', '6', '7', '8', '9',
  ':', ';', '<', '=', '>', '?', '@',
  'A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K', 'L', 'M',
  'N', 'O', 'P', 'Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z',
  '[', '\\', ']', '^', '_', '`',
  'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i', 'j', 'k', 'l', 'm',
  'n', 'o', 'p', 'q', 'r', 's', 't', 'u', 'v', 'w', 'x', 'y', 'z',
  '{', '|', '}', '~',
  '—', '–', '•', '✖', '◌', '●', '○', '─', '│', '·', '…', '→', '←', '↑', '↓', '✓', '✗', '▲', '▼',
];

for (const ch of CHARS) {
  if (!hasGlyph(ch)) throw new Error(`gen_font: font.ts has no glyph for ${JSON.stringify(ch)}`);
}

function zigStringLit(s) {
  let out = '"';
  for (const ch of s) {
    if (ch === '\\') out += '\\\\';
    else if (ch === '"') out += '\\"';
    else out += ch;
  }
  return out + '"';
}

function rowsLit(rows) {
  return `Rows{ ${rows.map((r) => zigStringLit(r)).join(', ')} }`;
}

const lines = [];
lines.push('// font.zig — generated from ../../src/viewer/native/font.ts by');
lines.push('// zig/tools/gen_font.mjs. DO NOT EDIT BY HAND.');
lines.push('//');
lines.push('// To regenerate after font.ts changes (and update CHARS in the');
lines.push('// generator if new glyphs were added):');
lines.push('//');
lines.push('//   npx tsx zig/tools/gen_font.mjs > zig/src/viewer/font.zig');
lines.push('//');
lines.push('// 5×7 ASCII-art bitmap font, 6×12 px glyph cell at scale 1 (5×7 ink');
lines.push('// + 1px advance gap + leading). Integer scaling for larger sizes keeps');
lines.push('// text measurement pure computation, deterministic across platforms —');
lines.push('// the same property src/viewer/native/font.ts documents.');
lines.push('');
lines.push('const std = @import("std");');
lines.push('');
lines.push(`pub const GLYPH_W: u32 = ${GLYPH_W};`);
lines.push(`pub const GLYPH_H: u32 = ${GLYPH_H};`);
lines.push(`pub const ADVANCE: f32 = ${ADVANCE};`);
lines.push(`pub const LINE_HEIGHT: f32 = ${LINE_HEIGHT};`);
lines.push(`pub const ASCENT_PAD: f32 = ${ASCENT_PAD};`);
lines.push(`pub const BASE_SIZE: f32 = ${BASE_SIZE};`);
lines.push('');
lines.push('/// Integer scale factor for a requested font size in px.');
lines.push('pub fn scaleFor(size: ?f32) f32 {');
lines.push('    const s = size orelse 0;');
lines.push('    if (s <= 0) return 1;');
lines.push('    return @max(1, @round(s / BASE_SIZE));');
lines.push('}');
lines.push('');
lines.push('fn charLen(s: []const u8) usize {');
lines.push('    return std.unicode.utf8CountCodepoints(s) catch s.len;');
lines.push('}');
lines.push('');
lines.push('/// Measured advance width of a string in px at the given scale.');
lines.push('pub fn textWidth(text: []const u8, scale: f32) f32 {');
lines.push('    return @as(f32, @floatFromInt(charLen(text))) * ADVANCE * scale;');
lines.push('}');
lines.push('');
lines.push(`pub const Rows = [${GLYPH_H}][]const u8;`);
lines.push('');
// font.ts's FALLBACK glyph is not exported; it's a fixed box outline used
// for characters the font doesn't cover, so it's transcribed here rather
// than looked up.
const FALLBACK_ROWS = ['XXXXX', 'X...X', 'X...X', 'X...X', 'X...X', 'X...X', 'XXXXX'];
lines.push(`const FALLBACK: Rows = ${rowsLit(FALLBACK_ROWS)};`);

lines.push('');
lines.push('const GLYPHS = std.StaticStringMap(Rows).initComptime(.{');
for (const ch of CHARS) {
  lines.push(`    .{ ${zigStringLit(ch)}, ${rowsLit(glyph(ch))} },`);
}
lines.push('});');
lines.push('');
lines.push('const DESCENDER_SET = std.StaticStringMap(void).initComptime(.{');
for (const ch of DESCENDERS) {
  lines.push(`    .{ ${zigStringLit(ch)}, {} },`);
}
lines.push('});');
lines.push('');
lines.push('/// Bitmap rows for a character: GLYPH_H strings of GLYPH_W where');
lines.push("/// 'X' is on. `ch` is one UTF-8-encoded codepoint's byte slice.");
lines.push('pub fn glyph(ch: []const u8) Rows {');
lines.push('    return GLYPHS.get(ch) orelse FALLBACK;');
lines.push('}');
lines.push('');
lines.push('/// Whether the font has real coverage for a character.');
lines.push('pub fn hasGlyph(ch: []const u8) bool {');
lines.push('    return GLYPHS.has(ch);');
lines.push('}');
lines.push('');
lines.push('/// Lowercase letters whose tails should drop below the baseline.');
lines.push('pub fn isDescender(ch: []const u8) bool {');
lines.push('    return DESCENDER_SET.has(ch);');
lines.push('}');
lines.push('');
lines.push('// ── Tests ──────────────────────────────────────────────────────────');
lines.push('');
lines.push('const testing = std.testing;');
lines.push('');
lines.push('test "glyph lookup returns real ink for a known character" {');
lines.push('    const rows = glyph("A");');
lines.push('    try testing.expectEqualStrings("XXXXX", rows[3]);');
lines.push('}');
lines.push('');
lines.push('test "glyph lookup falls back for an unknown character" {');
lines.push('    try testing.expect(!hasGlyph("\\u{1F600}"));');
lines.push('    const rows = glyph("\\u{1F600}");');
lines.push('    try testing.expectEqualStrings("XXXXX", rows[0]);');
lines.push('}');
lines.push('');
lines.push('test "descenders drop below the baseline" {');
lines.push('    try testing.expect(isDescender("g"));');
lines.push('    try testing.expect(isDescender("p"));');
lines.push('    try testing.expect(!isDescender("a"));');
lines.push('}');
lines.push('');
lines.push('test "scaleFor rounds to the nearest integer scale" {');
lines.push('    try testing.expectEqual(@as(f32, 1), scaleFor(null));');
lines.push('    try testing.expectEqual(@as(f32, 1), scaleFor(12));');
lines.push('    try testing.expectEqual(@as(f32, 2), scaleFor(24));');
lines.push('    try testing.expectEqual(@as(f32, 1), scaleFor(-5));');
lines.push('}');
lines.push('');
lines.push('test "textWidth counts codepoints, not bytes" {');
lines.push('    try testing.expectEqual(@as(f32, 5 * ADVANCE), textWidth("hello", 1));');
lines.push('    try testing.expectEqual(@as(f32, 2 * ADVANCE), textWidth("—•", 1)); // multi-byte UTF-8');
lines.push('}');
lines.push('');

console.log(lines.join('\n'));
