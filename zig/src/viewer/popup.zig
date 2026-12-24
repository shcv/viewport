//! Where a popup goes: beside its anchor, on the side with room, and always
//! inside the window. One that needs more room than there is gets less, so a
//! scroll area in it scrolls.
const std = @import("std");
const types = @import("../core/types.zig");
const Rect = types.ComputedLayout;

/// Kept free around the edge of the window.
pub const MARGIN: f32 = 8;

pub fn area(window: Rect) Rect {
    const x = @min(MARGIN, window.width / 2);
    const y = @min(MARGIN, window.height / 2);
    return .{ .x = window.x + x, .y = window.y + y, .width = window.width - 2 * x, .height = window.height - 2 * y };
}

/// `size` is what it needs, at most the size of `area(window)`.
pub fn place(window: Rect, anchor_box: Rect, size: [2]f32, p: types.Popup) Rect {
    const free = area(window);
    if (p.side == .window) return .{
        .x = @round(free.x + (free.width - size[0]) / 2),
        .y = @round(free.y + (free.height - size[1]) / 2),
        .width = size[0],
        .height = size[1],
    };
    var anchor = anchor_box;
    if (p.x != null or p.y != null) anchor = .{ .x = anchor.x + (p.x orelse 0), .y = anchor.y + (p.y orelse 0) };
    const upright = p.side == .below or p.side == .above;
    const after = p.side == .below or p.side == .right;
    const gap = if (std.math.isFinite(p.gap)) p.gap else 0;
    const main = beside(
        if (upright) .{ free.y, free.height } else .{ free.x, free.width },
        if (upright) .{ anchor.y, anchor.height } else .{ anchor.x, anchor.width },
        size[@intFromBool(upright)],
        gap,
        after,
    );
    const cross = along(
        if (upright) .{ free.x, free.width } else .{ free.y, free.height },
        if (upright) .{ anchor.x, anchor.width } else .{ anchor.y, anchor.height },
        size[@intFromBool(!upright)],
        p.@"align",
    );
    return if (upright)
        .{ .x = cross[0], .y = main[0], .width = cross[1], .height = main[1] }
    else
        .{ .x = main[0], .y = cross[0], .width = main[1], .height = cross[1] };
}

// Both take and return a start and a length.

fn beside(free: [2]f32, anchor: [2]f32, wanted: f32, gap: f32, after: bool) [2]f32 {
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

fn along(free: [2]f32, anchor: [2]f32, len: f32, how: @FieldType(types.Popup, "align")) [2]f32 {
    const at = switch (how) {
        .start => anchor[0],
        .center => anchor[0] + (anchor[1] - len) / 2,
        .end => anchor[0] + anchor[1] - len,
    };
    return .{ @round(std.math.clamp(at, free[0], @max(free[0], free[0] + free[1] - len))), len };
}

test "a popup flips, shrinks and stays in the window" {
    const t = std.testing;
    const window: Rect = .{ .width = 400, .height = 300 };
    const anchor: Rect = .{ .x = 300, .y = 40, .width = 80, .height = 30 };
    try t.expectEqual(Rect{ .x = 272, .y = 74, .width = 120, .height = 100 }, place(window, anchor, .{ 120, 100 }, .{}));
    try t.expectEqual(Rect{ .x = 260, .y = 74, .width = 120, .height = 100 }, place(window, anchor, .{ 120, 100 }, .{ .@"align" = .end }));
    // No room above, so below.
    try t.expectEqual(@as(f32, 74), place(window, anchor, .{ 120, 100 }, .{ .side = .above }).y);
    // Enough on neither side: the larger, and shorter.
    const low: Rect = .{ .x = 20, .y = 200, .width = 80, .height = 30 };
    try t.expectEqual(Rect{ .x = 20, .y = 8, .width = 90, .height = 188 }, place(window, low, .{ 90, 260 }, .{}));
    try t.expectEqual(Rect{ .x = 176, .y = 40, .width = 120, .height = 100 }, place(window, anchor, .{ 120, 100 }, .{ .side = .right }));
    try t.expectEqual(Rect{ .x = 100, .y = 100, .width = 200, .height = 100 }, place(window, anchor, .{ 200, 100 }, .{ .side = .window }));
    // At a point, for a context menu.
    try t.expectEqual(Rect{ .x = 310, .y = 45, .width = 50, .height = 60 }, place(window, anchor, .{ 50, 60 }, .{ .x = 10, .y = 5, .gap = 0 }));
    // Whatever the anchor, the popup is in the window.
    var random = std.Random.DefaultPrng.init(1);
    const r = random.random();
    for (0..5000) |_| {
        const w: Rect = .{ .width = r.float(f32) * 500, .height = r.float(f32) * 500 };
        const free = area(w);
        const p: types.Popup = .{ .side = r.enumValue(@FieldType(types.Popup, "side")), .@"align" = r.enumValue(@FieldType(types.Popup, "align")), .gap = r.float(f32) * 10 };
        const box = place(w, .{ .x = r.float(f32) * 900 - 200, .y = r.float(f32) * 900 - 200, .width = r.float(f32) * 300, .height = r.float(f32) * 300 }, .{ r.float(f32) * free.width, r.float(f32) * free.height }, p);
        try t.expect(box.x >= free.x - 1 and box.y >= free.y - 1 and box.x + box.width <= free.x + free.width + 1 and box.y + box.height <= free.y + free.height + 1);
        try t.expect(box.width >= 0 and box.height >= 0);
    }
}
