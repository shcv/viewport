// shared_text.zig — Viewport's own text engine (`text/`, in Rust) as a
// `TextStack`. The host passes in the engine's function table, so this library
// neither links nor names the engine, and builds without it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const text_stack = @import("text_stack.zig");
const TextStack = text_stack.TextStack;
const ShapeOptions = text_stack.ShapeOptions;

const Glyph = extern struct { id: u32, cluster: u32, x_offset: f32, y_offset: f32, advance: f32 };
const Line = extern struct { start: usize, end: usize, width: f32 };
const Metrics = extern struct { width: f32, line_height: f32, baseline: f32 };
const Drawn = extern struct { pixels: [*]const u8, width: u32, height: u32, left: i32, top: i32, per_em: f32 };

/// Matches `Table` in `text/src/c.rs`, which says why flags are `u32`.
pub const Table = extern struct {
    context: *anyopaque,
    measure: *const fn (*anyopaque, [*]const u8, usize, f32, u32, u32, *Metrics) callconv(.c) void,
    shape: *const fn (*anyopaque, [*]const u8, usize, f32, u32, u32, *usize) callconv(.c) [*]const Glyph,
    wrap: *const fn (*anyopaque, [*]const u8, usize, f32, u32, u32, f32, *usize) callconv(.c) [*]const Line,
    draw: *const fn (*anyopaque, u32, f32, u32, u32, *Drawn) callconv(.c) u32,

    /// The number of the font added under this name, or -1.
    find: *const fn (*anyopaque, [*]const u8, usize) callconv(.c) i32,

    spans: *const fn (*anyopaque, [*]const u8, usize, f32, u32, u32, *usize) callconv(.c) [*]const text_stack.Span,

    wrap_runs: ?*const fn (*anyopaque, [*]const u8, usize, f32, u32, [*]const text_stack.WeightRun, usize, f32, *usize) callconv(.c) [*]const Line = null,

    pub fn fonts(self: *const Table) @import("faces.zig").Fonts {
        return .{ .context = self, .find = findFont };
    }

    /// The table must stay in place while the stack is in use.
    pub fn asTextStack(self: *const Table) TextStack {
        return .{
            .kind = .platform,
            .font_context = self.context,
            .ptr = @constCast(self),
            .measureLineFn = measureLine,
            .shapeLineFn = shapeLine,
            .rasterizeGlyphFn = rasterizeGlyph,
            .wrapFn = wrapLines,
            .wrapRunsFn = if (self.wrap_runs != null) wrapRuns else null,
            .spansFn = spans,
        };
    }
};

fn findFont(context: *const anyopaque, family: []const u8) ?u32 {
    const t: *const Table = @ptrCast(@alignCast(context));
    const id = t.find(t.context, family.ptr, family.len);
    return if (id < 0) null else @intCast(id);
}

fn of(ptr: *anyopaque) *const Table {
    return @ptrCast(@alignCast(ptr));
}

/// The engine reads 0 as its default size.
fn sizeOf(opts: ShapeOptions) f32 {
    return opts.size orelse 0;
}

fn measureLine(ptr: *anyopaque, text: []const u8, opts: ShapeOptions) text_stack.LineMetrics {
    const t = of(ptr);
    var m: Metrics = undefined;
    t.measure(t.context, text.ptr, text.len, sizeOf(opts), opts.look(), opts.family, &m);
    return .{ .width = m.width, .line_height = m.line_height, .baseline = m.baseline };
}

fn shapeLine(ptr: *anyopaque, allocator: Allocator, text: []const u8, opts: ShapeOptions) Allocator.Error![]text_stack.ShapedGlyph {
    const t = of(ptr);
    var count: usize = 0;
    const glyphs = t.shape(t.context, text.ptr, text.len, sizeOf(opts), opts.look(), opts.family, &count);
    const out = try allocator.alloc(text_stack.ShapedGlyph, count);
    for (out, glyphs[0..count]) |*to, g| to.* = .{
        .glyph_id = g.id,
        .cluster = g.cluster,
        .x_offset = g.x_offset,
        .y_offset = g.y_offset,
        .advance = g.advance,
    };
    return out;
}

fn spans(ptr: *anyopaque, a: Allocator, text: []const u8, opts: ShapeOptions) Allocator.Error![]const text_stack.Span {
    const t = of(ptr);
    var count: usize = 0;
    const data = t.spans(t.context, text.ptr, text.len, sizeOf(opts), opts.look(), opts.family, &count);
    return a.dupe(text_stack.Span, data[0..count]);
}

fn wrapLines(ptr: *anyopaque, allocator: Allocator, text: []const u8, opts: ShapeOptions, max_width: f32) Allocator.Error![]text_stack.LineRange {
    const t = of(ptr);
    var count: usize = 0;
    const lines = t.wrap(t.context, text.ptr, text.len, sizeOf(opts), opts.look(), opts.family, max_width, &count);
    const out = try allocator.alloc(text_stack.LineRange, count);
    for (out, lines[0..count]) |*to, l| to.* = .{ .start = l.start, .end = l.end, .width = l.width };
    return out;
}

fn wrapRuns(ptr: *anyopaque, allocator: Allocator, text: []const u8, opts: ShapeOptions, runs: []const text_stack.WeightRun, max_width: f32) Allocator.Error![]text_stack.LineRange {
    const t = of(ptr);
    var count: usize = 0;
    const lines = t.wrap_runs.?(t.context, text.ptr, text.len, sizeOf(opts), opts.family, runs.ptr, runs.len, max_width, &count);
    const out = try allocator.alloc(text_stack.LineRange, count);
    for (out, lines[0..count]) |*to, l| to.* = .{ .start = l.start, .end = l.end, .width = l.width };
    return out;
}

fn rasterizeGlyph(ptr: *anyopaque, allocator: Allocator, id: u32, opts: ShapeOptions, variant: text_stack.SubpixelVariant) TextStack.RasterizeError!text_stack.RasterizedGlyph {
    const t = of(ptr);
    var d: Drawn = undefined;
    if (t.draw(t.context, id, sizeOf(opts), opts.look(), @intFromEnum(variant), &d) == 0) return error.RasterizeFailed;
    const len = @as(usize, d.width) * d.height * @as(usize, if (d.per_em > 0) 4 else 1);
    return .{
        .width = d.width,
        .height = d.height,
        .bitmap = if (len == 0) &.{} else try allocator.dupe(u8, d.pixels[0..len]),
        .bearing_x = @floatFromInt(d.left),
        .bearing_y = @floatFromInt(d.top),
        .per_em = d.per_em,
    };
}

// ── Tests ──────────────────────────────────────────────────────────
// The engine has its own tests in `text/`. These use a stand-in where every
// character is 10 wide (12.3 in bold) and a line is 20 high.

const Fake = struct {
    var lines: [16]Line = undefined;

    fn advance(look: u32) f32 {
        return if (look & 0xffff >= 600) 12.3 else 10;
    }
    fn measure(_: *anyopaque, _: [*]const u8, len: usize, _: f32, look: u32, _: u32, out: *Metrics) callconv(.c) void {
        out.* = .{ .width = @as(f32, @floatFromInt(len)) * advance(look), .line_height = 20, .baseline = 15 };
    }
    fn shape(_: *anyopaque, _: [*]const u8, _: usize, _: f32, _: u32, _: u32, count: *usize) callconv(.c) [*]const Glyph {
        count.* = 0;
        return &.{};
    }
    /// Breaks anywhere.
    fn wrap(_: *anyopaque, _: [*]const u8, len: usize, _: f32, look: u32, _: u32, max_width: f32, count: *usize) callconv(.c) [*]const Line {
        const per: usize = @max(1, @as(usize, @intFromFloat(max_width / advance(look))));
        var n: usize = 0;
        var at: usize = 0;
        while (at < len) : (n += 1) {
            const end = @min(len, at + per);
            lines[n] = .{ .start = at, .end = end, .width = @as(f32, @floatFromInt(end - at)) * advance(look) };
            at = end;
        }
        count.* = n;
        return &lines;
    }
    fn draw(_: *anyopaque, _: u32, _: f32, _: u32, _: u32, _: *Drawn) callconv(.c) u32 {
        return 0;
    }
    fn find(_: *anyopaque, _: [*]const u8, _: usize) callconv(.c) i32 {
        return -1;
    }
    fn noSpans(_: *anyopaque, _: [*]const u8, _: usize, _: f32, _: u32, _: u32, count: *usize) callconv(.c) [*]const text_stack.Span {
        count.* = 0;
        return &.{};
    }
    var context: u8 = 0;
    const table: Table = .{ .context = &context, .measure = measure, .shape = shape, .wrap = wrap, .draw = draw, .find = find, .spans = noSpans };
};

test "layout wraps with the stack's own widths, and knows about bold" {
    const layout = @import("layout.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stack = Fake.table.asTextStack();
    const plain = try layout.measureTextBlockWithStack(arena, &stack, "abcdefghij", 50, .{});
    try std.testing.expectEqual(@as(usize, 2), plain.lines.len);
    try std.testing.expectEqual(@as(f32, 50), plain.width);
    try std.testing.expectEqual(@as(f32, 40), plain.height);
    const bold = try layout.measureTextBlockWithStack(arena, &stack, "abcdefghij", 50, .{ .weight = .bold });
    try std.testing.expectEqual(@as(usize, 3), bold.lines.len);
    try std.testing.expectEqualStrings("ij", bold.lines[2]);
}

test "a glyph the engine cannot draw is an error, not a crash" {
    const stack = Fake.table.asTextStack();
    try std.testing.expectError(error.RasterizeFailed, stack.rasterizeGlyph(std.testing.allocator, 1, .{}, .none));
    const glyphs = try stack.shapeLine(std.testing.allocator, "ab", .{});
    defer std.testing.allocator.free(glyphs);
    try std.testing.expectEqual(@as(usize, 0), glyphs.len);
}

test "a box sized to its text is never narrower than the text" {
    const layout = @import("layout.zig");
    const tree = @import("../core/tree.zig");
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var kids = [_]@import("../core/types.zig").VNode{
        .{ .id = 2, .node_type = .text, .props = .{ .content = "abcd", .weight = .bold }, .children = &.{} },
    };
    var t = tree.createRenderTree(arena);
    try tree.setTreeRoot(&t, .{ .id = 1, .node_type = .box, .props = .{ .direction = .row }, .children = &kids });
    var engine = layout.LayoutEngine.init(allocator);
    defer engine.deinit();
    const stack = Fake.table.asTextStack();
    engine.setTextStack(&stack);
    var result = try engine.layout(t.root.?, 300, 100);
    defer result.deinit(allocator);
    // The text is 49.2 wide.
    try std.testing.expectEqual(@as(f32, 50), tree.findById(&t, 2).?.computed_layout.?.width);
}
