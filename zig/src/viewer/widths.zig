//! How wide a viewer's letters are, for an app that has no fonts. The app lays
//! its page out with them as the viewer does, except for what depends on pairs
//! of letters and on named fonts. So sizes that a component asks for, such as
//! how far an area scrolls, are right to about a letter.
const std = @import("std");
const types = @import("../core/types.zig");
const text_stack = @import("text_stack.zig");
const TextStack = text_stack.TextStack;
const Options = text_stack.ShapeOptions;
const Allocator = std.mem.Allocator;

const FIRST = ' ';
const COUNT = '~' - FIRST + 1;
/// They are measured at this size, and written as thousandths of it.
const EM = 1000;

/// As the value of a cell: whole numbers with spaces between, in this order.
pub const Widths = struct {
    /// Of text without a size of its own, in hundredths.
    size: f32,
    /// The height of a line as part of the size.
    line: f32,
    /// Of letters beyond ASCII, and of those as wide as they are high.
    other: f32,
    full: f32,
    /// ASCII from the space on, normal and bold.
    normal: [COUNT]f32,
    bold: [COUNT]f32,

    const NUMBERS = 4 + 2 * COUNT;
    /// No text of one is longer.
    pub const LONGEST = NUMBERS * 6;

    pub fn of(stack: *const TextStack) Widths {
        const base = if (stack.faces) |f| f.base else @import("faces.zig").Resolved{};
        var out: Widths = undefined;
        out.size = base.size;
        const plain: Options = .{ .size = EM, .family = base.family, .line_height = base.line_height };
        const space = stack.measureLine(" ", plain);
        out.line = space.line_height / EM;
        out.other = stack.measureLine("é", plain).width / EM;
        out.full = stack.measureLine("字", plain).width / EM;
        for ([_]*[COUNT]f32{ &out.normal, &out.bold }, [_]types.FontWeight{ .normal, .bold }) |all, weight| {
            var o = plain;
            o.weight = weight;
            for (all, 0..) |*to, i| to.* = stack.measureLine(&.{@intCast(FIRST + i)}, o).width / EM;
        }
        return out;
    }

    /// Changes when `of` would.
    pub fn sign(stack: ?*const TextStack) [4]f32 {
        const s = stack orelse return @splat(0);
        const base = if (s.faces) |f| f.base else @import("faces.zig").Resolved{};
        const sample = "The quick brown fox: 0123456789";
        const plain: Options = .{ .size = base.size, .family = base.family, .line_height = base.line_height };
        var bold = plain;
        bold.weight = .bold;
        const m = s.measureLine(sample, plain);
        return .{ base.size, m.line_height, m.width, s.measureLine(sample, bold).width };
    }

    pub fn write(w: *const Widths, into: *[LONGEST]u8) []const u8 {
        var out: std.Io.Writer = .fixed(into);
        out.print("{d}", .{whole(w.size, 100)}) catch unreachable;
        for ([_]f32{ w.line, w.other, w.full }) |v| out.print(" {d}", .{whole(v, EM)}) catch unreachable;
        for ([_]*const [COUNT]f32{ &w.normal, &w.bold }) |all| for (all) |v| out.print(" {d}", .{whole(v, EM)}) catch unreachable;
        return out.buffered();
    }

    fn whole(v: f32, by: f32) u32 {
        return @intFromFloat(std.math.clamp(@round(v * by), 0, 10_000));
    }

    pub fn read(text: []const u8) !Widths {
        var out: Widths = undefined;
        var it = std.mem.splitScalar(u8, text, ' ');
        out.size = try next(&it, 100);
        for ([_]*f32{ &out.line, &out.other, &out.full }) |to| to.* = try next(&it, EM);
        for ([_]*[COUNT]f32{ &out.normal, &out.bold }) |all| for (all) |*to| {
            to.* = try next(&it, EM);
        };
        if (it.next() != null or out.size < 1 or out.line < 0.1) return error.BadWidths;
        return out;
    }

    fn next(it: *std.mem.SplitIterator(u8, .scalar), by: f32) !f32 {
        const v = std.fmt.parseInt(u32, it.next() orelse return error.BadWidths, 10) catch return error.BadWidths;
        if (v > 10_000) return error.BadWidths;
        return @as(f32, @floatFromInt(v)) / by;
    }

    /// Measures, but has nothing to draw with. The widths have to stay where
    /// they are.
    pub fn asTextStack(w: *Widths) TextStack {
        return .{ .kind = .platform, .ptr = w, .measureLineFn = measureLine, .shapeLineFn = shapeLine, .rasterizeGlyphFn = nothing, .wrapFn = wrap };
    }

    fn advance(w: *const Widths, letter: []const u8, o: Options) f32 {
        if (letter[0] < 0x80) {
            if (letter[0] < FIRST or letter[0] > '~') return 0;
            const i = letter[0] - FIRST;
            const heavy = std.math.clamp((@as(f32, @floatFromInt(@intFromEnum(o.weight))) - 400) / 300, 0, 1);
            return w.normal[i] + (w.bold[i] - w.normal[i]) * heavy;
        }
        const code = std.unicode.utf8Decode(letter) catch return w.other;
        return switch (code) {
            // Marks on the letter before.
            0x300...0x36f, 0x200b...0x200f, 0xfe00...0xfe0f => 0,
            0x1100...0x115f, 0x2e80...0xa4cf, 0xac00...0xd7a3, 0xf900...0xfaff, 0xff00...0xff60, 0x1f300...0x1faff, 0x20000...0x3fffd => w.full,
            else => w.other,
        };
    }

    fn next_letter(text: []const u8, at: usize) []const u8 {
        const len = std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
        return text[at..@min(text.len, at + len)];
    }

    fn measure(w: *const Widths, text: []const u8, o: Options) f32 {
        var out: f32 = 0;
        var at: usize = 0;
        while (at < text.len) {
            const letter = next_letter(text, at);
            out += w.advance(letter, o);
            at += letter.len;
        }
        return out * (o.size orelse w.size);
    }

    fn of_ptr(ptr: *anyopaque) *const Widths {
        return @ptrCast(@alignCast(ptr));
    }

    fn measureLine(ptr: *anyopaque, text: []const u8, o: Options) text_stack.LineMetrics {
        const w = of_ptr(ptr);
        const size = o.size orelse w.size;
        const line = @max(1, @round(size * w.line));
        return .{ .width = w.measure(text, o), .line_height = line, .baseline = line / 2 + size * 0.36 };
    }

    /// Breaks at spaces, and in a word only if it is too long for a line.
    fn wrap(ptr: *anyopaque, a: Allocator, text: []const u8, o: Options, most: f32) Allocator.Error![]text_stack.LineRange {
        const w = of_ptr(ptr);
        const size = o.size orelse w.size;
        var out: std.ArrayList(text_stack.LineRange) = .empty;
        var start: usize = 0;
        var width: f32 = 0;
        // Where the line could end, and how wide it is up to there.
        var space: ?usize = null;
        var until: f32 = 0;
        var at: usize = 0;
        while (at < text.len) {
            const letter = next_letter(text, at);
            if (letter[0] == '\n') {
                try out.append(a, .{ .start = start, .end = at, .width = width });
                at += 1;
                start = at;
                width = 0;
                space = null;
                continue;
            }
            const wide = w.advance(letter, o) * size;
            if (letter[0] == ' ') {
                space = at;
                until = width;
            } else if (width + wide > most and at > start) {
                if (space) |s| {
                    try out.append(a, .{ .start = start, .end = s, .width = until });
                    start = s + 1;
                    width = w.measure(text[start..at], o);
                } else {
                    try out.append(a, .{ .start = start, .end = at, .width = width });
                    start = at;
                    width = 0;
                }
                space = null;
            }
            width += wide;
            at += letter.len;
        }
        try out.append(a, .{ .start = start, .end = text.len, .width = width });
        return out.toOwnedSlice(a);
    }

    fn shapeLine(ptr: *anyopaque, a: Allocator, text: []const u8, o: Options) Allocator.Error![]text_stack.ShapedGlyph {
        const w = of_ptr(ptr);
        var out: std.ArrayList(text_stack.ShapedGlyph) = .empty;
        errdefer out.deinit(a);
        var at: usize = 0;
        while (at < text.len) {
            const letter = next_letter(text, at);
            try out.append(a, .{ .text = letter, .glyph_id = std.unicode.utf8Decode(letter) catch 0xfffd, .cluster = @intCast(at), .advance = w.advance(letter, o) * (o.size orelse w.size) });
            at += letter.len;
        }
        return out.toOwnedSlice(a);
    }

    fn nothing(_: *anyopaque, _: Allocator, _: u32, _: Options, _: text_stack.SubpixelVariant) TextStack.RasterizeError!text_stack.RasterizedGlyph {
        return error.RasterizeFailed;
    }
};

const t = std.testing;

test "widths survive the wire, and wrap" {
    var canonical = text_stack.canonical();
    var w = Widths.of(&canonical);
    var buffer: [Widths.LONGEST]u8 = undefined;
    const text = w.write(&buffer);
    var back = try Widths.read(text);
    try t.expectApproxEqAbs(w.normal[20], back.normal[20], 0.001);
    try t.expectApproxEqAbs(w.line, back.line, 0.001);
    for ([_][]const u8{ "", "1400 1", "x", text[0 .. text.len - 4] }) |bad| try t.expectError(error.BadWidths, Widths.read(bad));

    back.normal = @splat(0.5);
    back.size = 10;
    const stack = back.asTextStack();
    const lines = try stack.wrapFn.?(stack.ptr, t.allocator, "one two\nthreefourfive a", .{}, 30);
    defer t.allocator.free(lines);
    const wanted = [_][2]usize{ .{ 0, 3 }, .{ 4, 7 }, .{ 8, 14 }, .{ 14, 20 }, .{ 20, 23 } };
    try t.expectEqual(wanted.len, lines.len);
    for (wanted, lines) |x, l| try t.expect(x[0] == l.start and x[1] == l.end);
    try t.expectEqual(15, stack.measureLine("one", .{}).width);
}
