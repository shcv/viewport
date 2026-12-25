//! Shapes in whole frames: what is drawn, in which order, and what is hit.
const std = @import("std");
const types = @import("../core/types.zig");
const embedded = @import("../viewer/embedded.zig");
const interaction = @import("../viewer/interaction.zig");
const ui_mod = @import("ui.zig");
const w = @import("widgets.zig");
const Host = ui_mod.Host;
const t = std.testing;

const red: types.ColorRef = .{ .literal = "#ff0000" };

test "shapes keep their order, are cut into tiles, and are kept" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var revision: u32 = 0;
    for (0..3) |turn| {
        try host.begin(.{ .width = 400, .height = 2000 }, .none);
        while (try host.next()) |ui| {
            const node = ui.begin("big", .box, .{ .width = .{ .number = 320 }, .height = .{ .number = 320 }, .background = red });
            defer ui.end();
            var p = ui.outline();
            p.circle(160, 160, 160);
            ui.shape(node, &p, null);
            _ = ui.add("over", .box, .{ .width = .{ .number = 10 }, .height = .{ .number = 10 }, .background = .{ .literal = "#0000ff" } });
        }
        const list = try (try host.finish()).drawList(1);
        var edge: usize = 0;
        var covered: f32 = 0;
        for (list.rects[0..list.rect_count], 0..) |r, i| {
            if (r.color[2] == 1) try t.expectEqual(list.rect_count - 1, i);
            if (r.color[3] >= 0) continue;
            if (r.style[0] < 0) covered += r.rect[2] * r.rect[3] else edge += 1;
        }
        // Most of it needs no coverage.
        try t.expect(edge > 20 and edge < 60);
        try t.expect(covered > 0.6 * std.math.pi * 160 * 160 and covered < std.math.pi * 160 * 160);
        if (turn == 0) revision = list.atlas_revision else try t.expectEqual(revision, list.atlas_revision);
    }
}

test "only what is drawn of a shape is hit" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    try host.begin(.{ .width = 400, .height = 300 }, .none);
    var ids: [2]u32 = undefined;
    while (try host.next()) |ui| {
        const node = ui.add("solid", .box, .{ .width = .{ .number = 100 }, .height = .{ .number = 50 }, .background = red, .interactive = .clickable });
        var p = ui.outline();
        p.polygon(&.{ .{ 0, 0 }, .{ 100, 0 }, .{ 0, 50 } });
        ui.shape(node, &p, null);
        const line = ui.add("line", .box, .{ .width = .{ .number = 100 }, .height = .{ .number = 50 }, .border = .{ .width = .{ .uniform = 1 }, .color = red }, .interactive = .clickable });
        ui.shape(line, &p, null);
        ids = .{ node.id, line.id };
    }
    const f = try host.finish();
    const root = f.tree.root;
    const a = f.bounds(ids[0]).?;
    try t.expectEqual(ids[0], interaction.targetAt(root, a.x + 20, a.y + 20).?.id);
    try t.expect(interaction.targetAt(root, a.x + 80, a.y + 40) == null);
    const b = f.bounds(ids[1]).?;
    try t.expect(interaction.targetAt(root, b.x + 20, b.y + 20) == null);
    try t.expectEqual(ids[1], interaction.targetAt(root, b.x + 50, b.y + 27).?.id);
}

test "an icon of the app, a size of its own, and a huge shape" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    try host.begin(.{ .width = 400, .height = 300 }, .none);
    var id: u32 = 0;
    while (try host.next()) |ui| {
        _ = w.button(ui, "own", .{ .label = "Own", .drawing = "M4 12h16M12 4v16", .icon_only = true });
        _ = ui.begin(null, .box, .{ .direction = .row });
        const node = ui.add("sized", .box, .{ .background = red });
        id = node.id;
        var p = ui.outline();
        p.rect(0, 0, 40, 30);
        ui.shape(node, &p, .{ 40, 30 });
        ui.end();
        const huge = ui.add("huge", .box, .{ .width = .{ .number = 50 }, .height = .{ .number = 50 }, .background = red });
        var q = ui.outline();
        q.circle(0, 0, 100_000);
        ui.shape(huge, &q, null);
    }
    const f = try host.finish();
    try t.expectEqual(40, f.bounds(id).?.width);
    try t.expectEqual(30, f.bounds(id).?.height);
    const list = try f.drawList(1);
    try t.expect(list.rect_count < 200);
    try t.expect(list.atlas_height < 1024);
}

test "a shape that changes all the time does not fill the atlas, and neither does a dense one" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var height: u32 = 0;
    for (0..60) |i| {
        try host.begin(.{ .width = 400, .height = 300 }, .none);
        while (try host.next()) |ui| {
            const node = ui.add("big", .box, .{ .width = .{ .number = 300 }, .height = .{ .number = 300 }, .background = red });
            var p = ui.outline();
            p.circle(150, 150, 100 + @as(f32, @floatFromInt(i)) / 7);
            ui.shape(node, &p, null);
        }
        const list = try (try host.finish()).drawList(1);
        if (i == 10) height = list.atlas_height;
        if (i > 10) try t.expectEqual(height, list.atlas_height);
    }
    // Lines everywhere in a large window. The box after them is still drawn.
    try host.begin(.{ .width = 1800, .height = 1800 }, .none);
    while (try host.next()) |ui| {
        const node = ui.add("dense", .box, .{ .width = .{ .number = 1800 }, .height = .{ .number = 1700 }, .border = .{ .width = .{ .uniform = 1 }, .color = red } });
        var p = ui.outline();
        for (0..180) |i| {
            const x: f32 = @floatFromInt(i * 10);
            p.move(x, 0);
            p.line(x + 5, 1700);
        }
        ui.shape(node, &p, null);
        _ = ui.add("after", .box, .{ .width = .{ .number = 10 }, .height = .{ .number = 10 }, .background = .{ .literal = "#0000ff" } });
    }
    const list = try (try host.finish()).drawList(1);
    try t.expectEqual(1, list.rects[list.rect_count - 1].color[2]);
}

test "pictures take their size, and go with what leaves" {
    const pose: types.Pose = .{ .opacity = 0 };
    var host = try Host.init(t.allocator);
    defer host.deinit();
    const pixels: [20 * 10 * 4]u8 = @splat(200);
    for (0..4) |turn| {
        try host.begin(.{ .width = 300, .height = 200, .time = 1000 + 40 * @as(f64, @floatFromInt(turn)) }, .none);
        while (try host.next()) |ui| {
            if (turn == 0) ui.picture(3, 20, 10, &pixels);
            const outer = ui.begin(null, .box, .{ .direction = .column, .@"align" = .start });
            _ = outer;
            defer ui.end();
            if (turn < 2) _ = w.picture(ui, "a", .{ .exit = pose, .transition = .{ .duration = 100 } }, .{ .slot = 3, .name = "Sample" });
            _ = w.picture(ui, "b", .{ .width = .{ .number = 60 } }, .{ .slot = 3 });
        }
        const frame = try host.finish();
        const list = try frame.drawList(2);
        var seen: usize = 0;
        for (list.rects[0..list.rect_count]) |r| if (r.color[3] <= -2) {
            try t.expectEqual(3, r.color[0]);
            // The one that leaves fades, over the other.
            if (turn == 2 and seen == 1) {} else if (turn == 3 and seen == 1) try t.expect(r.color[3] > -3 and r.color[3] < -2) else try t.expectEqual(-3, r.color[3]);
            if (seen == 0) try t.expectEqual(@as(f32, if (turn >= 2) 60 else 20) * 2, r.rect[2]);
            seen += 1;
        };
        try t.expectEqual(2, seen);
        try t.expectEqual(1, list.picture_count);
        try t.expectEqual(@as(usize, if (turn >= 2) 0 else 1), (try frame.snapshot()).nodes.len);
    }
}
