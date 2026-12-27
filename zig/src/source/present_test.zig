//! Data that arrives unknown, shown and used through a `Host`.
const std = @import("std");
const types = @import("../core/types.zig");
const data = @import("../core/data.zig");
const design = @import("design.zig");
const present = @import("present.zig");
const ui_mod = @import("ui.zig");
const Host = ui_mod.Host;
const t = std.testing;

const App = struct {
    d: data.Data,
    s: present.State,
    host: Host,

    fn init(format: data.Format, bytes: []const u8) !App {
        return .{ .d = try data.read(t.allocator, format, bytes), .s = .init(t.allocator), .host = try .init(t.allocator) };
    }

    fn deinit(app: *App) void {
        app.host.deinit();
        app.s.deinit();
        app.d.deinit();
    }

    fn step(app: *App, m: ?ui_mod.Message) !void {
        try app.host.begin(.{ .width = 600, .height = 400 }, if (m) |v| try app.host.read(v) else .none);
        while (try app.host.next()) |ui| present.show(ui, "data", &app.d, &app.s, .{ .height = 300 });
        _ = try app.host.finish();
    }

    /// The middle of the element that shows this text.
    fn find(app: *App, node: *const types.RenderNode, text: []const u8) ?[2]f32 {
        if (node.props.content) |s| if (std.mem.eql(u8, s, text)) {
            const r = app.host.frame.?.bounds(node.id).?;
            return .{ r.x + r.width / 2, r.y + r.height / 2 };
        };
        for (node.children.items) |child| if (app.find(child, text)) |found| return found;
        return null;
    }

    fn at(app: *App, text: []const u8) ?[2]f32 {
        return app.find(app.host.frame.?.tree.root.?, text);
    }

    fn click(app: *App, text: []const u8) !void {
        const p = app.at(text) orelse return error.NotShown;
        try app.step(.{ .kind = "down", .x = p[0], .y = p[1], .a = 1 });
        try app.step(.{ .kind = "up", .x = p[0], .y = p[1] });
    }
};

test "a table to sort and filter" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(t.allocator);
    try text.appendSlice(t.allocator, "name,n\n");
    for (0..20) |i| try text.print(t.allocator, "row{d},{d}\n", .{ i, i * 7 % 20 });
    var app = try App.init(.csv, text.items);
    defer app.deinit();
    try app.step(null);
    try app.step(null);
    try t.expect(app.at("20 rows") != null);
    try app.click("n");
    try t.expectEqual(data.Sort{ .field = 1 }, app.s.sort.?);
    try app.click("n");
    try t.expect(app.s.sort.?.down);
    try t.expectEqual(19, app.d.rows[app.s.order.?[0]][1].whole);
    try app.s.query.appendSlice(t.allocator, "row1");
    app.s.order = blk: {
        t.allocator.free(app.s.order.?);
        break :blk null;
    };
    try app.step(null);
    try t.expect(app.at("11 of 20 rows") != null);
}

test "a tree to open" {
    var app = try App.init(.json, "{\"a\":{\"b\":{\"c\":{\"d\":{\"e\":{\"deep\":1}}}}}}");
    defer app.deinit();
    try app.step(null);
    try app.step(null);
    try t.expect(app.at("d") != null and app.at("deep") == null);
    const lines = app.s.lines.items.len;
    try app.click("a");
    try app.step(.{ .kind = "key", .text = "ArrowLeft" });
    try t.expectEqual(1, app.s.lines.items.len);
    try app.step(.{ .kind = "key", .text = "ArrowRight" });
    try t.expectEqual(lines, app.s.lines.items.len);
}

test "a layout that came with the data, which can only show" {
    var app = try App.init(.json, "[{\"who\":\"one\",\"n\":5,\"ok\":true},{\"who\":\"two\",\"n\":10,\"ok\":false}]");
    defer app.deinit();
    var inner = [_]types.VNode{
        .{ .id = 2, .node_type = .text, .props = .{ .action = "quit", .interactive = .clickable, .color = .{ .literal = "javascript" } }, .children = &.{} },
        .{ .id = 3, .node_type = .box, .props = .{ .height = .{ .number = 5 }, .layer = 9, .flags = .{ .modal = true } }, .children = &.{} },
        .{ .id = 4, .node_type = .image, .props = .{ .picture = .{ .slot = 7 } }, .children = &.{} },
    };
    const bytes = try design.encode(t.allocator, .{
        .height = 40,
        .root = .{ .id = 1, .node_type = .input, .props = .{ .direction = .row }, .children = &inner },
        .binds = &.{
            .{ .node = 2, .to = .content, .field = 1 },
            .{ .node = 3, .to = .width, .field = 2, .high = 80 },
            .{ .node = 3, .to = .background, .field = 3, .choices = &.{.{ .when = "yes", .color = .{ .literal = "#00ff00" } }} },
        },
    });
    defer t.allocator.free(bytes);
    app.d.view = bytes;
    // Through a snapshot, as it would arrive.
    const sent = try data.snapshot(t.allocator, &app.d);
    defer t.allocator.free(sent);
    app.d.deinit();
    app.d = try data.read(t.allocator, .isoform, sent);
    try app.step(null);
    try app.step(null);
    try t.expectEqual(40, app.s.own.?);
    try t.expect(app.at("one") != null and app.at("two") != null and app.at("who") == null);

    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const d = try design.decode(arena.allocator(), bytes);
    try t.expectEqual(types.NodeType.box, d.root.node_type);
    const p = d.root.children;
    try t.expect(p[0].props.action == null and p[0].props.interactive == null and p[0].props.color == null);
    try t.expect(p[1].props.layer == null and p[1].props.flags == null and p[2].props.picture == null);
    try t.expectEqualStrings("#00ff00", d.binds[2].choices[0].color.?.literal);

    // However it is damaged, there is still something to see.
    const bad = try t.allocator.dupe(u8, bytes);
    defer t.allocator.free(bad);
    for (0..bytes.len) |i| {
        bad[i] ^= 0x2b;
        defer bad[i] = bytes[i];
        app.d.view = bad;
        app.s.deinit();
        app.s = .init(t.allocator);
        try app.step(null);
    }
    app.d.view = "nothing";
    app.s.deinit();
    app.s = .init(t.allocator);
    try app.step(null);
    try app.step(null);
    try t.expect(app.s.own == null and app.at("who") != null);
}
