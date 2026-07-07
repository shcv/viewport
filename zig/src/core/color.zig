// color.zig — Color math for expression cells.
//
// Mirrors ../../../src/core/color.ts. OKLCH is the working space for all
// color opcodes (perceptual lightness, no HSL "muddy gray" mixing path).
// Wire representation of colors is a string ('#rrggbb', '#rrggbbaa',
// 'oklch(L C H)', 'oklch(L C H / A)'); the evaluator parses to an internal
// Color and formats back at the end of resolution.
//
// Conversion math follows Björn Ottosson's OKLab reference implementation.
// Gamut mapping is chroma-reduction binary search in OKLCH (the CSS Color 4
// approach), not naive RGB clipping.

const std = @import("std");

pub const Color = struct {
    /// Perceptual lightness, 0–1.
    l: f64,
    /// Chroma, 0+ (sRGB gamut tops out around 0.37).
    c: f64,
    /// Hue in degrees, 0–360.
    h: f64,
    /// Alpha, 0–1.
    alpha: f64,
};

// ── Parsing ─────────────────────────────────────────────────────────

/// Parse a color string. Returns null if unrecognized. Caller does not
/// need to free anything: parsing never allocates.
pub fn parseColor(s: []const u8) ?Color {
    const str = std.mem.trim(u8, s, " \t\r\n");
    if (str.len == 0) return null;

    if (str[0] == '#') return parseHex(str);
    if (std.ascii.startsWithIgnoreCase(str, "oklch(")) return parseOklch(str);
    if (std.ascii.startsWithIgnoreCase(str, "rgba(") or std.ascii.startsWithIgnoreCase(str, "rgb(")) {
        return parseRgb(str);
    }
    return null;
}

fn parseNumberOrPercent(s: []const u8) ?f64 {
    if (s.len == 0) return null;
    if (s[s.len - 1] == '%') {
        const v = std.fmt.parseFloat(f64, s[0 .. s.len - 1]) catch return null;
        return v / 100.0;
    }
    return std.fmt.parseFloat(f64, s) catch null;
}

fn hexNibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

fn hex1(ch: u8) ?f64 {
    const n = hexNibble(ch) orelse return null;
    // Single hex digit duplicated (e.g. '#f00' -> 'ff0000').
    const byte = n * 16 + n;
    return @as(f64, @floatFromInt(byte)) / 255.0;
}

fn hex2(hi: u8, lo: u8) ?f64 {
    const h = hexNibble(hi) orelse return null;
    const l = hexNibble(lo) orelse return null;
    const byte = h * 16 + l;
    return @as(f64, @floatFromInt(byte)) / 255.0;
}

fn parseHex(str: []const u8) ?Color {
    const hex = str[1..];
    var r: f64 = undefined;
    var g: f64 = undefined;
    var b: f64 = undefined;
    var a: f64 = 1.0;
    switch (hex.len) {
        3, 4 => {
            r = hex1(hex[0]) orelse return null;
            g = hex1(hex[1]) orelse return null;
            b = hex1(hex[2]) orelse return null;
            if (hex.len == 4) a = hex1(hex[3]) orelse return null;
        },
        6, 8 => {
            r = hex2(hex[0], hex[1]) orelse return null;
            g = hex2(hex[2], hex[3]) orelse return null;
            b = hex2(hex[4], hex[5]) orelse return null;
            if (hex.len == 8) a = hex2(hex[6], hex[7]) orelse return null;
        },
        else => return null,
    }
    return srgbToColor(r, g, b, a);
}

/// Split `inner` (the text between the parens) on whitespace and an
/// optional leading '/' before the alpha term. Returns up to 4 tokens.
fn splitOklchArgs(inner: []const u8, out: *[4][]const u8) usize {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, inner, " \t/");
    while (it.next()) |tok| {
        if (n >= 4) break;
        out[n] = tok;
        n += 1;
    }
    return n;
}

fn parseOklch(str: []const u8) ?Color {
    const open = std.mem.indexOfScalar(u8, str, '(') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, str, ')') orelse return null;
    if (close < open) return null;
    const inner = str[open + 1 .. close];
    var toks: [4][]const u8 = undefined;
    const n = splitOklchArgs(inner, &toks);
    if (n < 3) return null;
    const l = parseNumberOrPercent(toks[0]) orelse return null;
    const c = std.fmt.parseFloat(f64, toks[1]) catch return null;
    const h = std.fmt.parseFloat(f64, toks[2]) catch return null;
    const alpha: f64 = if (n >= 4) (parseNumberOrPercent(toks[3]) orelse return null) else 1.0;
    return .{ .l = l, .c = c, .h = h, .alpha = alpha };
}

fn parseRgb(str: []const u8) ?Color {
    const open = std.mem.indexOfScalar(u8, str, '(') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, str, ')') orelse return null;
    if (close < open) return null;
    const inner = str[open + 1 .. close];
    var toks: [4][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, inner, " \t,/");
    while (it.next()) |tok| {
        if (n >= 4) break;
        toks[n] = tok;
        n += 1;
    }
    if (n < 3) return null;
    const r = std.fmt.parseFloat(f64, toks[0]) catch return null;
    const g = std.fmt.parseFloat(f64, toks[1]) catch return null;
    const b = std.fmt.parseFloat(f64, toks[2]) catch return null;
    const alpha: f64 = if (n >= 4) (parseNumberOrPercent(toks[3]) orelse return null) else 1.0;
    return srgbToColor(r / 255.0, g / 255.0, b / 255.0, alpha);
}

// ── sRGB ↔ OKLCH ────────────────────────────────────────────────────

fn srgbToLinear(c: f64) f64 {
    return if (c <= 0.04045) c / 12.92 else std.math.pow(f64, (c + 0.055) / 1.055, 2.4);
}

fn linearToSrgb(c: f64) f64 {
    return if (c <= 0.0031308) c * 12.92 else 1.055 * std.math.pow(f64, c, 1.0 / 2.4) - 0.055;
}

/// Convert sRGB (0–1 components) to an OKLCH Color.
pub fn srgbToColor(r: f64, g: f64, b: f64, alpha: f64) Color {
    const lr = srgbToLinear(r);
    const lg = srgbToLinear(g);
    const lb = srgbToLinear(b);

    const l_ = 0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb;
    const m_ = 0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb;
    const s_ = 0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb;

    const l3 = std.math.cbrt(l_);
    const m3 = std.math.cbrt(m_);
    const s3 = std.math.cbrt(s_);

    const L = 0.2104542553 * l3 + 0.793617785 * m3 - 0.0040720468 * s3;
    const A = 1.9779984951 * l3 - 2.428592205 * m3 + 0.4505937099 * s3;
    const B = 0.0259040371 * l3 + 0.7827717662 * m3 - 0.808675766 * s3;

    const c = std.math.sqrt(A * A + B * B);
    var h = std.math.atan2(B, A) * 180.0 / std.math.pi;
    if (h < 0) h += 360.0;

    return .{ .l = L, .c = c, .h = h, .alpha = alpha };
}

/// Convert an OKLCH Color to sRGB components (0–1, possibly out of gamut).
pub fn colorToSrgb(color: Color) struct { r: f64, g: f64, b: f64 } {
    const hRad = color.h * std.math.pi / 180.0;
    const A = color.c * std.math.cos(hRad);
    const B = color.c * std.math.sin(hRad);
    const L = color.l;

    const l3 = L + 0.3963377774 * A + 0.2158037573 * B;
    const m3 = L - 0.1055613458 * A - 0.0638541728 * B;
    const s3 = L - 0.0894841775 * A - 1.291485548 * B;

    const l_ = l3 * l3 * l3;
    const m_ = m3 * m3 * m3;
    const s_ = s3 * s3 * s3;

    const lr = 4.0767416621 * l_ - 3.3077115913 * m_ + 0.2309699292 * s_;
    const lg = -1.2684380046 * l_ + 2.6097574011 * m_ - 0.3413193965 * s_;
    const lb = -0.0041960863 * l_ - 0.7034186147 * m_ + 1.707614701 * s_;

    return .{ .r = linearToSrgb(lr), .g = linearToSrgb(lg), .b = linearToSrgb(lb) };
}

fn inSrgbGamut(color: Color) bool {
    const rgb = colorToSrgb(color);
    const eps = 1e-6;
    return rgb.r >= -eps and rgb.r <= 1 + eps and
        rgb.g >= -eps and rgb.g <= 1 + eps and
        rgb.b >= -eps and rgb.b <= 1 + eps;
}

/// Map a color into sRGB gamut by binary-searching chroma downward
/// (hue-preserving, per CSS Color 4), rather than clipping RGB channels.
pub fn clampToGamut(color: Color) Color {
    if (color.l <= 0) return .{ .l = 0, .c = 0, .h = color.h, .alpha = color.alpha };
    if (color.l >= 1) return .{ .l = 1, .c = 0, .h = color.h, .alpha = color.alpha };
    if (inSrgbGamut(color)) return color;

    var lo: f64 = 0;
    var hi: f64 = color.c;
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        const mid = (lo + hi) / 2;
        var candidate = color;
        candidate.c = mid;
        if (inSrgbGamut(candidate)) {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    var result = color;
    result.c = lo;
    return result;
}

// ── Formatting ──────────────────────────────────────────────────────

/// Format as '#rrggbb' or '#rrggbbaa' (gamut-mapped into sRGB). Writes
/// into `buf`, which must be at least 9 bytes; returns the used slice.
pub fn formatColor(color: Color, buf: []u8) []const u8 {
    const mapped = clampToGamut(color);
    const rgb = colorToSrgb(mapped);
    const to255 = struct {
        fn f(v: f64) u8 {
            const clamped = @max(0.0, @min(255.0, @round(v * 255.0)));
            return @intFromFloat(clamped);
        }
    }.f;
    const r = to255(rgb.r);
    const g = to255(rgb.g);
    const b = to255(rgb.b);
    if (mapped.alpha < 1) {
        const a = to255(mapped.alpha);
        return std.fmt.bufPrint(buf, "#{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{ r, g, b, a }) catch unreachable;
    }
    return std.fmt.bufPrint(buf, "#{x:0>2}{x:0>2}{x:0>2}", .{ r, g, b }) catch unreachable;
}

// ── Contrast ────────────────────────────────────────────────────────

pub const ContrastAlgorithm = enum {
    wcag2,
};

/// WCAG 2.x relative luminance of a color (alpha ignored).
fn relativeLuminance(color: Color) f64 {
    const rgb = colorToSrgb(clampToGamut(color));
    const clamp01 = struct {
        fn f(v: f64) f64 {
            return @max(0.0, @min(1.0, v));
        }
    }.f;
    return 0.2126 * srgbToLinear(clamp01(rgb.r)) +
        0.7152 * srgbToLinear(clamp01(rgb.g)) +
        0.0722 * srgbToLinear(clamp01(rgb.b));
}

/// Contrast ratio between two colors. The algorithm is a named, swappable
/// parameter (the CSS `contrast-color()` hedge): only 'wcag2' is
/// implemented today.
pub fn contrastRatio(a: Color, b: Color, algorithm: ContrastAlgorithm) ?f64 {
    switch (algorithm) {
        .wcag2 => {
            const la = relativeLuminance(a);
            const lb = relativeLuminance(b);
            const hi = @max(la, lb);
            const lo = @min(la, lb);
            return (hi + 0.05) / (lo + 0.05);
        },
    }
}

// ── Tests ──────────────────────────────────────────────────────────

test "parse and format hex round trip" {
    const c = parseColor("#3355cc").?;
    var buf: [16]u8 = undefined;
    const formatted = formatColor(c, &buf);
    try std.testing.expectEqualStrings("#3355cc", formatted);
}

test "parse short hex" {
    const c = parseColor("#f00").?;
    var buf: [16]u8 = undefined;
    const formatted = formatColor(c, &buf);
    try std.testing.expectEqualStrings("#ff0000", formatted);
}

test "parse hex with alpha" {
    const c = parseColor("#3355cc80").?;
    try std.testing.expect(c.alpha < 0.51 and c.alpha > 0.49);
}

test "parse oklch" {
    const c = parseColor("oklch(0.5 0.1 200)").?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), c.l, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), c.c, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 200), c.h, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), c.alpha, 1e-9);
}

test "parse oklch with alpha" {
    const c = parseColor("oklch(0.5 0.1 200 / 0.5)").?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), c.alpha, 1e-9);
}

test "parse rgb" {
    const c = parseColor("rgb(51, 85, 204)").?;
    var buf: [16]u8 = undefined;
    const formatted = formatColor(c, &buf);
    try std.testing.expectEqualStrings("#3355cc", formatted);
}

test "unrecognized string returns null" {
    try std.testing.expect(parseColor("not-a-color") == null);
}

test "gamut clamp keeps in-gamut colors unchanged" {
    const c = Color{ .l = 0.5, .c = 0.0, .h = 200, .alpha = 1 };
    const mapped = clampToGamut(c);
    try std.testing.expectApproxEqAbs(c.c, mapped.c, 1e-9);
}

test "contrast ratio: black vs white is 21" {
    const black = Color{ .l = 0, .c = 0, .h = 0, .alpha = 1 };
    const white = Color{ .l = 1, .c = 0, .h = 0, .alpha = 1 };
    const ratio = contrastRatio(black, white, .wcag2).?;
    try std.testing.expectApproxEqAbs(@as(f64, 21.0), ratio, 0.01);
}

test "contrast ratio is symmetric" {
    const a = parseColor("#3355cc").?;
    const b = parseColor("#fafafa").?;
    const r1 = contrastRatio(a, b, .wcag2).?;
    const r2 = contrastRatio(b, a, .wcag2).?;
    try std.testing.expectApproxEqAbs(r1, r2, 1e-9);
}
