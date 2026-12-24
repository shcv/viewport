//! The shared layout of a text node. Both painters and intrinsic measurement
//! consume the same line breaks, styled advances, font size and alignment.
//! Slices live in the caller's frame arena or borrow the node's text.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const text_runs = @import("../core/text_runs.zig");
const layout = @import("layout.zig");
const text = @import("text_stack.zig");
const Stack = text.TextStack;
const Options = text.ShapeOptions;
const Segment = text_runs.RunSegment;

pub const Line = struct {
    start: usize,
    segments: []const Segment,
    width: f32,
    /// Includes horizontal scrolling and alignment, relative to the box.
    x: f32,
};

pub const Paragraph = struct {
    lines: []const Line,
    options: Options,
    width: f32,
    height: f32,
    line_height: f32,
    /// The uncut width of the longest line, for a scrollbar or tooltip.
    extent: f32,

    pub fn build(a: Allocator, stack: ?*const Stack, n: *const types.RenderNode, available: f32) Allocator.Error!Paragraph {
        const limit = @max(0, available);
        const mode = n.look.text_overflow orelse .wrap;
        const content = if (n.extra.runs != null) try text_runs.textOf(a, n) else n.props.content orelse "";
        var opts = layout.baseOptions(stack, n);
        const wrapped = if (mode == .wrap) try wrap(a, stack, content, opts, n.extra.runs, limit) else try hardLines(a, content);
        const lines = try a.alloc(Line, wrapped.len);
        var extent: f32 = 0;
        for (lines, wrapped) |*line, slice| {
            const segments = try pieces(a, n, slice);
            line.* = .{ .start = slice.start, .segments = segments, .width = advance(stack, opts, segments), .x = 0 };
            extent = @max(extent, line.width);
        }
        if (mode == .shrink and extent > limit) {
            const k = if (stack) |s| if (s.faces) |faces| faces.scale else 1 else 1;
            const size = opts.size orelse if (stack != null) @as(f32, 14) else layout.BASE_SIZE;
            const floor = @min(size, @max(1, (n.look.min_text_size orelse 10) * k));
            opts.size = @max(floor, size * limit / extent);
            // Bitmap fonts only have integer magnifications.
            if (stack == null) opts.size = @max(floor, @floor(layout.scaleFor(size) * limit / extent) * layout.BASE_SIZE);
            extent = 0;
            for (lines) |*line| {
                line.width = advance(stack, opts, line.segments);
                extent = @max(extent, line.width);
            }
        }
        var width: f32 = 0;
        const offset = if (mode == .scroll) std.math.clamp(n.props.scroll_left orelse 0, 0, @max(0, extent - limit)) else 0;
        for (lines, wrapped) |*line, slice| {
            if (mode == .ellipsis and line.width > limit + 0.01) {
                line.segments = try elide(a, stack, opts, line.segments, slice.text, limit);
                line.width = advance(stack, opts, line.segments);
            }
            const slack = @max(0, limit - line.width);
            line.x = switch (n.look.text_align orelse .left) {
                .left => @as(f32, 0),
                .center => slack / 2,
                .right => slack,
            } - offset;
            width = @max(width, line.width);
        }
        const h = if (stack) |s| s.measureLine("", opts).line_height else if (opts.line_height) |factor|
            @max(1, @round((opts.size orelse layout.BASE_SIZE) * factor))
        else
            layout.LINE_HEIGHT * layout.scaleFor(opts.size);
        // Round intrinsic widths up to avoid rewrapping at fractional advances.
        // An elided label still asks for all the space it is allowed to use.
        if (mode == .ellipsis) width = extent;
        return .{ .lines = lines, .options = opts, .width = if (mode == .wrap) @min(@ceil(width), @max(width, limit)) else @min(@ceil(width), limit), .height = @as(f32, @floatFromInt(lines.len)) * h, .line_height = h, .extent = extent };
    }
};

pub fn withRun(base: Options, run: types.TextRun) Options {
    var out = base;
    if (run.weight) |w| out.weight = w;
    if (run.italic) |v| out.italic = v;
    return out;
}

fn pieces(a: Allocator, n: *const types.RenderNode, slice: layout.WrappedLine) ![]const Segment {
    if (n.extra.runs) |runs| return text_runs.sliceRuns(a, runs, slice.start, slice.start + slice.text.len);
    return a.dupe(Segment, &.{.{ .text = slice.text, .run = .{ .text = slice.text } }});
}

fn advance(stack: ?*const Stack, opts: Options, segments: []const Segment) f32 {
    var width: f32 = 0;
    for (segments) |seg| width += if (stack) |s| s.measureLine(seg.text, withRun(opts, seg.run)).width else layout.textWidth(seg.text, layout.scaleFor(opts.size));
    return width;
}

fn hardLines(a: Allocator, content: []const u8) ![]layout.WrappedLine {
    const lines = try a.alloc(layout.WrappedLine, std.mem.countScalar(u8, content, '\n') + 1);
    var it = std.mem.splitScalar(u8, content, '\n');
    var at: usize = 0;
    for (lines) |*line| {
        const value = it.next().?;
        line.* = .{ .start = at, .text = std.mem.trimEnd(u8, value, "\r") };
        at += value.len + 1;
    }
    return lines;
}

fn wrap(a: Allocator, stack: ?*const Stack, content: []const u8, opts: Options, runs: ?[]const types.TextRun, limit: f32) ![]layout.WrappedLine {
    var base = opts;
    if (runs) |styled| {
        if (styled.len == 1) {
            base = withRun(base, styled[0]);
        } else if (stack) |s| {
            if (s.wrapRunsFn) |measure| {
                const weights = try a.alloc(text.WeightRun, styled.len);
                var end: usize = 0;
                for (styled, weights) |run, *weight| {
                    end += run.text.len;
                    weight.* = .{ .end = end, .look = withRun(opts, run).look() };
                }
                const ranges = try measure(s.ptr, a, content, opts, weights, limit);
                const lines = try a.alloc(layout.WrappedLine, ranges.len);
                for (lines, ranges) |*line, r| line.* = .{ .start = r.start, .text = content[r.start..r.end] };
                return lines;
            }
            // Conservative fallback for custom engines without styled wrapping.
            for (styled) |run| if (run.weight) |w| {
                if (@intFromEnum(w) > @intFromEnum(base.weight)) base.weight = w;
            };
        }
    }
    return layout.wrapLines(a, stack, content, limit, base);
}

fn elide(a: Allocator, stack: ?*const Stack, opts: Options, segments: []const Segment, value: []const u8, limit: f32) ![]const Segment {
    // The bitmap font contains printable ASCII only.
    const marker = if (stack != null) "…" else "...";
    const ends = blk: {
        if (stack) |s| if (s.spansFn) |get| {
            const spans = try get(s.ptr, a, value, opts);
            if (spans.len != 0) {
                const ends = try a.alloc(usize, spans.len);
                for (ends, spans) |*to, span| to.* = span.end;
                break :blk ends;
            }
        };
        var ends: std.ArrayList(usize) = .empty;
        for (value, 0..) |_, i| if (i + 1 == value.len or value[i + 1] & 0xc0 != 0x80) {
            try ends.append(a, i + 1);
        };
        break :blk ends.items;
    };
    // Shape the visibly joined suffix too. Measuring the two parts in
    // isolation gets kerning and bidi placement wrong.
    var lo: usize = 0;
    var hi: usize = ends.len;
    var best: []const Segment = &.{};
    while (lo <= hi) {
        const n = lo + (hi - lo) / 2;
        const stop = if (n == 0) 0 else ends[n - 1];
        const candidate = try withMarker(a, segments, std.mem.trimEnd(u8, value[0..stop], " \t").len, marker);
        if (advance(stack, opts, candidate) <= limit + 0.01) {
            best = candidate;
            lo = n + 1;
        } else {
            if (n == 0) break;
            hi = n - 1;
        }
    }
    return best;
}

fn withMarker(a: Allocator, segments: []const Segment, end: usize, marker: []const u8) ![]const Segment {
    const out = try a.alloc(Segment, segments.len);
    var left = end;
    for (segments, 0..) |seg, i| {
        out[i] = seg;
        if (left <= seg.text.len) {
            out[i].text = try std.mem.concat(a, u8, &.{ seg.text[0..left], marker });
            return out[0 .. i + 1];
        }
        left -= seg.text.len;
    }
    return out;
}

test "a limited label keeps its original text and chooses an overflow policy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = std.testing;
    var node = try types.RenderNode.init(a, 1, .text, .{ .content = "école à Tokyo" });
    const look = try node.editLook();
    look.text_overflow = .ellipsis;
    const short = try Paragraph.build(a, null, &node, 42);
    try t.expectEqualStrings("écol...", short.lines[0].segments[0].text);
    try t.expectEqualStrings("école à Tokyo", node.props.content.?);
    look.text_overflow = .scroll;
    node.props.scroll_left = 1000;
    const scrolled = try Paragraph.build(a, null, &node, 42);
    try t.expectEqual(@as(f32, 42) - scrolled.extent, scrolled.lines[0].x);
    look.text_overflow = .clip;
    const clipped = try Paragraph.build(a, null, &node, 42);
    try t.expectEqual(@as(f32, 0), clipped.lines[0].x);
    try t.expectEqual(@as(usize, 1), clipped.lines.len);
    look.text_overflow = .wrap;
    node.props.content = "あいうえお";
    const wrapped = try Paragraph.build(a, null, &node, 12);
    try t.expectEqual(@as(usize, 3), wrapped.lines.len);
    try t.expectEqualStrings("うえ", wrapped.lines[1].segments[0].text);
    try t.expectEqual(@as(usize, 6), wrapped.lines[1].start);
    look.text_overflow = .shrink;
    look.size = 36;
    look.min_text_size = 24;
    const shrunk = try Paragraph.build(a, null, &node, 10);
    try t.expectEqual(@as(f32, 24), shrunk.options.size.?);
    try t.expectEqual(@as(f32, 24), shrunk.height);
}

test "ellipsis retains style across a run boundary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const node = try types.RenderNode.init(arena.allocator(), 1, .text, .{ .runs = &.{
        .{ .text = "Q. " }, .{ .text = "Unabridged", .weight = .bold },
    }, .text_overflow = .ellipsis });
    const label = try Paragraph.build(arena.allocator(), null, &node, 48);
    try std.testing.expectEqualStrings("Un...", label.lines[0].segments[1].text);
    try std.testing.expect(label.lines[0].segments[1].run.weight == .bold);
}
