// text_runs.zig — Text-run helpers for the inline-run text model.
//
// Mirrors ../../../src/core/text-runs.ts. A text node's content is either
// a plain `node.props.content: []const u8` or an array of styled
// `props.runs: []const TextRun` (mutually exclusive; `runs` wins when
// present). Everything that only needs the plain characters — text
// projection, wrapping/measurement, hit-testing, quality checks — goes
// through `textOf`. Renderers that paint per-run styling use `sliceRuns`
// to map a character range (e.g. one wrapped line) back onto the runs
// that cover it, splitting a run if the range falls mid-run.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");

const TextRun = types.TextRun;

const stars: [1024]u8 = @splat('*');

/// The text a field shows: its value, or a star for each character of a
/// password.
pub fn shownValue(node: *const types.RenderNode) ?[]const u8 {
    const value = node.props.value orelse return null;
    if (!(node.props.secret orelse false)) return value;
    return stars[0..@min(stars.len, std.unicode.utf8CountCodepoints(value) catch value.len)];
}

/// Plain-text content of a text node: runs joined, or the content string.
/// Returns a borrowed slice when there is exactly one run or only
/// `content`; joining multiple runs requires `allocator` to own the
/// concatenation, so this function always allocates when `runs.len != 1`
/// to keep a single, simple ownership rule: **the caller always owns the
/// returned slice and must free it** (mirrors `content`/single-run being
/// dupe'd too, at the cost of one extra allocation in the common case —
/// acceptable given callers already run inside an arena in the layout and
/// paint passes).
pub fn textOf(allocator: Allocator, node: *const types.RenderNode) ![]const u8 {
    if (node.extra.runs) |runs| {
        var total: usize = 0;
        for (runs) |r| total += r.text.len;
        const out = try allocator.alloc(u8, total);
        var pos: usize = 0;
        for (runs) |r| {
            @memcpy(out[pos .. pos + r.text.len], r.text);
            pos += r.text.len;
        }
        return out;
    }
    return try allocator.dupe(u8, node.props.content orelse "");
}

pub const RunSegment = struct {
    text: []const u8,
    run: TextRun,
};

/// Absolute start byte offset of each run within the joined plain text.
fn runOffsets(allocator: Allocator, runs: []const TextRun) ![]usize {
    const offsets = try allocator.alloc(usize, runs.len);
    var pos: usize = 0;
    for (runs, 0..) |r, i| {
        offsets[i] = pos;
        pos += r.text.len;
    }
    return offsets;
}

/// The runs (or partial runs) covering the [start, end) byte range of the
/// joined plain text. A run whose text straddles the range boundary is
/// sliced to just the overlapping substring, so this works for both hard
/// line breaks that fall on run boundaries and mid-run wrap points.
/// Returned segments borrow from `runs[i].text`; the segments slice
/// itself is allocator-owned (caller frees).
pub fn sliceRuns(allocator: Allocator, runs: []const TextRun, start: usize, end: usize) ![]RunSegment {
    const offsets = try runOffsets(allocator, runs);
    defer allocator.free(offsets);

    var out: std.ArrayList(RunSegment) = .empty;
    for (runs, 0..) |run, i| {
        const run_start = offsets[i];
        const run_end = run_start + run.text.len;
        const seg_start = @max(start, run_start);
        const seg_end = @min(end, run_end);
        if (seg_start < seg_end) {
            try out.append(allocator, .{
                .text = run.text[seg_start - run_start .. seg_end - run_start],
                .run = run,
            });
        }
    }
    return out.toOwnedSlice(allocator);
}

pub const LineOffset = struct { start: usize, end: usize };

/// Line offsets for a plain text split on '\n' only (no word wrap).
pub fn hardLineOffsets(allocator: Allocator, text: []const u8) ![]LineOffset {
    var out: std.ArrayList(LineOffset) = .empty;
    var start: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        try out.append(allocator, .{ .start = start, .end = start + line.len });
        start += line.len + 1;
    }
    return out.toOwnedSlice(allocator);
}

// ── Tests ──────────────────────────────────────────────────────────

const testing = std.testing;

test "textOf returns content when there are no runs" {
    const a = testing.allocator;
    const s = try textOf(a, &try .init(a, 1, .text, .{ .content = "hello" }));
    defer a.free(s);
    try testing.expectEqualStrings("hello", s);
}

test "textOf joins runs" {
    const a = testing.allocator;
    const runs = [_]TextRun{ .{ .text = "foo" }, .{ .text = "bar" } };
    var node = try types.RenderNode.init(a, 1, .text, .{ .runs = &runs });
    defer node.deinit();
    const s = try textOf(a, &node);
    defer a.free(s);
    try testing.expectEqualStrings("foobar", s);
}

test "sliceRuns splits a run that straddles the range boundary" {
    const a = testing.allocator;
    const runs = [_]TextRun{ .{ .text = "hello " }, .{ .text = "world" } };
    const segs = try sliceRuns(a, &runs, 3, 8);
    defer a.free(segs);
    try testing.expectEqual(@as(usize, 2), segs.len);
    try testing.expectEqualStrings("lo ", segs[0].text);
    try testing.expectEqualStrings("wo", segs[1].text);
}

test "hardLineOffsets splits on newlines only" {
    const a = testing.allocator;
    const lines = try hardLineOffsets(a, "ab\ncde\nf");
    defer a.free(lines);
    try testing.expectEqual(@as(usize, 3), lines.len);
    try testing.expectEqual(LineOffset{ .start = 0, .end = 2 }, lines[0]);
    try testing.expectEqual(LineOffset{ .start = 3, .end = 6 }, lines[1]);
    try testing.expectEqual(LineOffset{ .start = 7, .end = 8 }, lines[2]);
}
