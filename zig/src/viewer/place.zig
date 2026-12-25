//! Where an element with a `place` goes: beside its anchor or over it. One in
//! a layer of its own is always inside the window. It takes the side with room,
//! and one that needs more room than there is gets less, so a scroll area in it
//! scrolls. Others may be cut off, like what they are attached to.
const std = @import("std");
const types = @import("../core/types.zig");
const Rect = types.ComputedLayout;
const Place = types.Place;

/// Kept free around the edge of the window, beside an anchor.
pub const MARGIN: f32 = 8;

/// A start and a length.
const Span = [2]f32;

pub const Spot = struct {
    window: Rect,
    anchor: Rect,
    place: Place,
    /// It has a layer of its own.
    lifted: bool,

    /// The most room it can have. Measure its size with this.
    pub fn limit(s: Spot) [2]f32 {
        var out: [2]f32 = undefined;
        for (&out, 0..) |*most, axis| {
            const window = span(s.window, axis);
            most.* = if (s.place.side != .over) @max(0, window[1] - 2 * @min(MARGIN, window[1] / 2)) else window[1];
            const to = s.within(axis) orelse continue;
            const sized = if (s.place.anchor == Place.WINDOW) s.lifted else false;
            if (sized or s.how(axis) == .fill) most.* = if (s.lifted) @min(most.*, to[1]) else to[1];
        }
        return out;
    }

    /// `size` is what it needs, at most `limit`.
    pub fn rect(s: Spot, size: [2]f32) Rect {
        var out: [2]Span = undefined;
        for (&out, 0..) |*to, axis| {
            const window = span(s.window, axis);
            const m = if (s.place.side == .over) 0 else @min(MARGIN, window[1] / 2);
            const free: Span = if (s.lifted) .{ window[0] + m, @max(0, window[1] - 2 * m) } else .{ -1e6, 2e6 };
            to.* = if (s.within(axis)) |over| along(free, over, if (s.how(axis) == .fill) s.limit()[axis] else size[axis], s.how(axis)) else //
                beside(free, s.around(axis), size[axis], finite(s.place.gap), s.place.side == .below or s.place.side == .right);
        }
        return .{ .x = out[0][0], .y = out[1][0], .width = out[0][1], .height = out[1][1] };
    }

    /// The anchor, or a point in it.
    fn around(s: Spot, axis: usize) Span {
        const a = span(s.anchor, axis);
        if (s.place.x == null and s.place.y == null) return a;
        return .{ a[0] + finite((if (axis == 0) s.place.x else s.place.y) orelse 0), 0 };
    }

    /// What it is lined up with on this axis, or null if it is beside it.
    fn within(s: Spot, axis: usize) ?Span {
        const a = s.around(axis);
        const gap = finite(s.place.gap);
        return switch (s.place.side) {
            .over => .{ a[0] + gap, @max(0, a[1] - 2 * gap) },
            .below, .above => if (axis == 0) a else null,
            .right, .left => if (axis == 1) a else null,
        };
    }

    fn how(s: Spot, axis: usize) Place.Line {
        return if (s.place.side == .over and axis == 1) s.place.align_y else s.place.@"align";
    }
};

fn span(r: Rect, axis: usize) Span {
    return if (axis == 0) .{ r.x, r.width } else .{ r.y, r.height };
}

fn finite(v: f32) f32 {
    return if (std.math.isFinite(v)) v else 0;
}

fn beside(free: Span, anchor: Span, wanted: f32, gap: f32, after: bool) Span {
    const end = free[0] + free[1];
    const room_after = std.math.clamp(end - (anchor[0] + anchor[1] + gap), 0, free[1]);
    const room_before = std.math.clamp(anchor[0] - gap - free[0], 0, free[1]);
    const room = if (after) room_after else room_before;
    const other = if (after) room_before else room_after;
    const flip = wanted > room and other > room;
    const len = @min(wanted, if (flip) other else room);
    const at = if (after != flip) anchor[0] + anchor[1] + gap else anchor[0] - gap - len;
    return .{ @round(std.math.clamp(at, free[0], end - len)), len };
}

fn along(free: Span, anchor: Span, len: f32, how: Place.Line) Span {
    const at = switch (how) {
        .start, .fill => anchor[0],
        .center => anchor[0] + (anchor[1] - len) / 2,
        .end => anchor[0] + anchor[1] - len,
    };
    return .{ @round(std.math.clamp(at, free[0], @max(free[0], free[0] + free[1] - len))), len };
}

test "it flips, shrinks and stays in the window, but only in a layer" {
    const t = std.testing;
    const window: Rect = .{ .width = 400, .height = 300 };
    const anchor: Rect = .{ .x = 300, .y = 40, .width = 80, .height = 30 };
    const at = struct {
        fn at(a: Rect, size: [2]f32, p: Place) Rect {
            return (Spot{ .window = window, .anchor = a, .place = p, .lifted = true }).rect(size);
        }
    }.at;
    try t.expectEqual(Rect{ .x = 272, .y = 74, .width = 120, .height = 100 }, at(anchor, .{ 120, 100 }, .{ .gap = 4 }));
    try t.expectEqual(Rect{ .x = 260, .y = 74, .width = 120, .height = 100 }, at(anchor, .{ 120, 100 }, .{ .gap = 4, .@"align" = .end }));
    // No room above, so below.
    try t.expectEqual(@as(f32, 74), at(anchor, .{ 120, 100 }, .{ .gap = 4, .side = .above }).y);
    // Enough on neither side: the larger, and shorter.
    const low: Rect = .{ .x = 20, .y = 200, .width = 80, .height = 30 };
    try t.expectEqual(Rect{ .x = 20, .y = 8, .width = 90, .height = 188 }, at(low, .{ 90, 260 }, .{ .gap = 4 }));
    try t.expectEqual(Rect{ .x = 176, .y = 40, .width = 120, .height = 100 }, at(anchor, .{ 120, 100 }, .{ .gap = 4, .side = .right }));
    try t.expectEqual(Rect{ .x = 300, .y = 74, .width = 80, .height = 100 }, at(anchor, .{ 20, 100 }, .{ .gap = 4, .@"align" = .fill }));
    // Over the window.
    try t.expectEqual(Rect{ .x = 100, .y = 100, .width = 200, .height = 100 }, at(window, .{ 200, 100 }, .{ .side = .over, .@"align" = .center, .align_y = .center, .anchor = 0 }));
    try t.expectEqual(window, at(window, .{ 0, 0 }, .{ .side = .over, .@"align" = .fill, .align_y = .fill, .anchor = 0 }));
    try t.expectEqual(Rect{ .x = 284, .y = 244, .width = 100, .height = 40 }, at(window, .{ 100, 40 }, .{ .side = .over, .@"align" = .end, .align_y = .end, .gap = 16, .anchor = 0 }));
    // At a point, for a context menu.
    try t.expectEqual(Rect{ .x = 310, .y = 45, .width = 50, .height = 60 }, at(anchor, .{ 50, 60 }, .{ .x = 10, .y = 5 }));
    // A badge on a corner. Its parent may be partly out of the window.
    var badge: Spot = .{ .window = window, .anchor = .{ .x = 390, .y = -20, .width = 40, .height = 40 }, .place = .{ .side = .over, .@"align" = .end, .gap = -4 }, .lifted = false };
    try t.expectEqual(Rect{ .x = 424, .y = -24, .width = 10, .height = 10 }, badge.rect(.{ 10, 10 }));
    badge.place = .{ .side = .right, .gap = 2 };
    try t.expectEqual(Rect{ .x = 432, .y = -20, .width = 10, .height = 10 }, badge.rect(.{ 10, 10 }));
    // Whatever the anchor, in a layer it is in the window.
    var random = std.Random.DefaultPrng.init(1);
    const r = random.random();
    for (0..2000) |i| {
        const spot: Spot = .{
            .window = window,
            .anchor = .{ .x = r.float(f32) * 900 - 250, .y = r.float(f32) * 900 - 300, .width = r.float(f32) * 500, .height = r.float(f32) * 90 },
            .place = .{ .side = @enumFromInt(i % 5), .@"align" = r.enumValue(Place.Line), .align_y = r.enumValue(Place.Line), .gap = r.float(f32) * 40 - 20 },
            .lifted = true,
        };
        const most = spot.limit();
        const box = spot.rect(.{ r.float(f32) * most[0], r.float(f32) * most[1] });
        try t.expect(box.x >= 0 and box.y >= 0 and box.x + box.width <= 400.51 and box.y + box.height <= 300.51);
        try t.expect(box.width >= 0 and box.height >= 0);
    }
}
