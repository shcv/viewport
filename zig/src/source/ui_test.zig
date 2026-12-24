const std = @import("std");
const t = std.testing;
const types = @import("../core/types.zig");
const ui_mod = @import("ui.zig");
const w = @import("widgets.zig");
const semantics = @import("../viewer/semantics.zig");
const layout = @import("../viewer/layout.zig");
const tree_mod = @import("../core/tree.zig");
const Surface = @import("../viewer/surface.zig").Surface;
const Ui = ui_mod.Ui;
const Host = ui_mod.Host;

const App = struct {
    count: u32 = 0,
    seen: u32 = 0,
    builds: u32 = 0,
    page: usize = 0,
    height: f64 = 96,
    on: bool = false,
    notice: bool = false,
    drawing: bool = false,
    surface: u32 = 0,
    hits: u32 = 0,
    order: []const u32 = &.{ 7, 8, 9 },
    picked: ?u32 = null,
    broken: enum { none, duplicate, missing_end, extra_end } = .none,

    fn build(app: *App, ui: *Ui) void {
        app.builds += 1;
        app.seen = app.count;
        if (app.notice) _ = w.text(ui, "A notice that moves everything down");
        if (w.button(ui, "add", .{ .label = "Add", .action = "count.add" })) app.count += 1;
        if (w.tabs(ui, "pages", "Pages", &.{ "Plan", "Walls", "Roof" }, app.page)) |i| app.page = i;
        if (app.page == 1) {
            _ = ui.begin("panel", .box, .{});
            defer ui.end();
            if (w.number(ui, "height", .{ .name = "Wall height", .value = app.height, .min = 1, .max = 200 })) |v| app.height = v;
            if (w.checkbox(ui, "on", .{ .label = "Window", .checked = app.on })) app.on = !app.on;
        }
        for (app.order) |id| {
            ui.group(id);
            defer ui.endGroup();
            if (w.button(ui, "pick", .{ .label = "Pick" })) app.picked = id;
        }
        if (app.surface != 0 and ui.chosen(ui.host.objectId(app.surface, 1) catch 0)) app.hits += 1;
        app.surface = 0;
        if (app.drawing) app.surface = ui.add("plan", .canvas, .{ .surface = true, .width = .{ .number = 100 }, .height = .{ .number = 100 } }).id;
        switch (app.broken) {
            .none => {},
            .duplicate => _ = w.button(ui, "add", .{ .label = "Again" }),
            .missing_end => _ = ui.begin(null, .box, .{}),
            .extra_end => ui.end(),
        }
    }

    fn step(app: *App, host: *Host, event: ui_mod.Event) !void {
        try host.begin(.{ .width = 400, .height = 500 }, event);
        while (try host.next()) |ui| app.build(ui);
        if (app.surface != 0) {
            const area = Surface.get(&host.frame.?.tree, app.surface).?;
            try area.object(try host.objectId(app.surface, 1), .{ .width = 20, .height = 20 }, .{ .name = "Wall", .role = .button });
        }
        _ = try host.finish();
    }

    fn find(host: *Host, role: types.Role, name: []const u8) !u32 {
        return semantics.find((try host.frame.?.snapshot()).nodes, role, name).?.id;
    }
};

fn press(name: []const u8) ui_mod.Event {
    return .{ .input = .{ .input = .{ .kind = .key, .key_name = name } } };
}

fn click(id: u32) ui_mod.Event {
    return .{ .input = .{ .input = .{ .kind = .click, .target = id } } };
}

test "components keep their place, handle their own events and never show old data" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: App = .{};
    try app.step(&host, .none);
    try t.expectEqual(@as(u32, 1), app.builds);
    const add = try App.find(&host, .button, "Add");

    // A click builds twice, and the frame has the new count.
    try app.step(&host, click(add));
    try t.expectEqual(@as(u32, 1), app.count);
    try t.expectEqual(app.count, app.seen);
    try t.expectEqual(@as(u32, 3), app.builds);
    try t.expect(host.handled);

    // The same control by name, from an agent or shortcut.
    try app.step(&host, .{ .action = "count.add" });
    try app.step(&host, .{ .action = "count.missing" });
    try t.expectEqual(@as(u32, 2), app.count);
    try t.expect(!host.handled);

    // Something new above it changes neither the ID nor the focus.
    app.notice = true;
    try app.step(&host, .none);
    try t.expectEqual(add, try App.find(&host, .button, "Add"));
    try t.expectEqual(@as(?u32, add), host.viewer.core.focus_node);

    // Rows follow their data when the order changes.
    const row = host.frame.?.tree.root.?.children.items[3].id;
    app.order = &.{ 9, 8, 7 };
    try app.step(&host, .none);
    try t.expectEqual(row, host.frame.?.tree.root.?.children.items[5].id);
    try app.step(&host, click(row));
    try t.expectEqual(@as(?u32, 7), app.picked);
}

test "tabs move with the arrow keys, and state lasts as long as its component" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: App = .{};
    try app.step(&host, .none);
    try app.step(&host, .{ .input = .{ .input = .{ .kind = .focus, .target = try App.find(&host, .tab, "Plan") } } });
    try app.step(&host, press("ArrowRight"));
    try t.expectEqual(@as(usize, 1), app.page);
    try t.expectEqual(@as(?u32, try App.find(&host, .tab, "Walls")), host.viewer.core.focus_node);

    const height = try App.find(&host, .textbox, "Wall height");
    const known = host.known.count();
    try app.step(&host, .{ .input = .{ .input = .{ .kind = .focus, .target = height } } });
    // A half-typed number stays in the field and out of the app's data.
    try app.step(&host, .{ .input = .{ .replace = .{ .value = "-", .selection = .{ .anchor = 1, .caret = 1 } } } });
    try t.expectEqual(@as(f64, 96), app.height);
    var item = semantics.find((try host.frame.?.snapshot()).nodes, .textbox, "Wall height").?;
    try t.expectEqualStrings("-", item.value.?);
    try t.expect(item.invalid);
    try app.step(&host, .{ .input = .{ .replace = .{ .value = "101", .selection = .{ .anchor = 3, .caret = 3 } } } });
    try t.expectEqual(@as(f64, 101), app.height);
    try app.step(&host, press("ArrowUp"));
    try t.expectEqual(@as(f64, 102), app.height);
    // A change from elsewhere replaces what was typed.
    app.height = 50;
    try app.step(&host, .none);
    item = semantics.find((try host.frame.?.snapshot()).nodes, .textbox, "Wall height").?;
    try t.expectEqualStrings("50", item.value.?);
    // Leaving discards text that is not a number.
    try app.step(&host, .{ .input = .{ .replace = .{ .value = "x", .selection = .{ .anchor = 1, .caret = 1 } } } });
    try app.step(&host, .{ .input = .{ .input = .{ .kind = .blur } } });
    item = semantics.find((try host.frame.?.snapshot()).nodes, .textbox, "Wall height").?;
    try t.expectEqualStrings("50", item.value.?);

    app.page = 0;
    try app.step(&host, .none);
    try app.step(&host, .none);
    try t.expect(host.known.count() < known);
}

test "objects drawn on a surface keep presses and focus between frames" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: App = .{ .drawing = true };
    try app.step(&host, .none);
    const wall = try App.find(&host, .button, "Wall");
    const box = host.frame.?.bounds(wall).?;
    // Several frames pass between the press and the release.
    try app.step(&host, .{ .input = .{ .input = .{ .kind = .pointer_down, .x = box.x + 5, .y = box.y + 5, .buttons = 1 } } });
    try app.step(&host, .none);
    try t.expectEqual(@as(?u32, wall), host.viewer.core.pressed_node);
    try app.step(&host, .{ .input = .{ .input = .{ .kind = .pointer_up, .x = box.x + 5, .y = box.y + 5 } } });
    try t.expectEqual(@as(u32, 1), app.hits);
    try app.step(&host, press("Enter"));
    try t.expectEqual(@as(u32, 2), app.hits);
}

test "mistakes are reported, and the last good frame stays" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: App = .{};
    try app.step(&host, .none);
    const add = try App.find(&host, .button, "Add");
    app.broken = .duplicate;
    try t.expectError(error.DuplicateKey, app.step(&host, .none));
    app.broken = .missing_end;
    try t.expectError(error.MissingEnd, app.step(&host, .none));
    app.broken = .extra_end;
    try t.expectError(error.UnexpectedEnd, app.step(&host, .none));
    try t.expectEqual(add, try App.find(&host, .button, "Add"));
    app.broken = .none;
    try app.step(&host, click(add));
    try t.expectEqual(@as(u32, 1), app.count);
}

test "remembered sizes give the same layout as measuring every time" {
    var random = std.Random.DefaultPrng.init(42);
    const r = random.random();
    const Make = struct {
        fn node(a: std.mem.Allocator, rand: std.Random, depth: u32, id: *u32) !types.VNode {
            id.* += 1;
            const words = [_][]const u8{ "Wall", "Wall height in feet", "A longer note that has to wrap in a narrow box", "" };
            var p: types.NodeProps = .{};
            const kind: types.NodeType = if (depth == 0) ([_]types.NodeType{ .text, .text, .text, .input, .separator, .canvas })[rand.uintLessThan(usize, 6)] else if (rand.uintLessThan(u32, 8) == 0) .scroll else .box;
            if (kind == .text) {
                p.content = words[rand.uintLessThan(usize, words.len)];
                p.text_overflow = rand.enumValue(types.TextOverflow);
            }
            if (kind == .input) p.value = words[rand.uintLessThan(usize, 2)];
            if (rand.uintLessThan(u32, 4) == 0) p.flex = 1;
            if (rand.uintLessThan(u32, 6) == 0) p.width = if (rand.boolean()) .{ .number = 90 } else .{ .string = "50%" };
            if (rand.uintLessThan(u32, 8) == 0) p.height = if (rand.boolean()) .{ .number = 40 } else .{ .string = "30%" };
            if (rand.uintLessThan(u32, 6) == 0) p.max_width = 70;
            if (rand.uintLessThan(u32, 6) == 0) p.min_width = 120;
            const me = id.*;
            const kids = try a.alloc(types.VNode, if (depth == 0) 0 else rand.uintLessThan(usize, 4));
            for (kids) |*k| k.* = try node(a, rand, rand.uintLessThan(u32, depth), id);
            if (depth > 0) {
                p.direction = if (rand.boolean()) .row else .column;
                p.@"align" = rand.enumValue(types.Align);
                p.gap = if (rand.boolean()) 5 else null;
                if (kids.len > 0 and rand.uintLessThan(u32, 3) == 0) {
                    const rules = try a.alloc(types.SizeRule, 1);
                    rules[0] = .{ .source = .{ .natural_of = kids[0].id } };
                    kids[kids.len - 1].props.size_rules = rules;
                }
            }
            return .{ .id = me, .node_type = kind, .props = p, .children = kids };
        }
        fn same(x: *types.RenderNode, y: *types.RenderNode) !void {
            try t.expectEqual(x.computed_layout, y.computed_layout);
            for (x.children.items, y.children.items) |a, b| try same(a, b);
        }
    };
    for (0..1500) |_| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var id: u32 = 0;
        const root = try Make.node(a, r, 5, &id);
        var trees = [_]types.RenderTree{ tree_mod.createRenderTree(a), tree_mod.createRenderTree(a) };
        for (&trees, [_]bool{ true, false }) |*tree, remember| {
            try tree_mod.setTreeRoot(tree, root);
            var engine = layout.LayoutEngine.init(a);
            engine.remember = remember;
            _ = try engine.layout(tree.root.?, 260, 300);
        }
        try Make.same(trees[0].root.?, trees[1].root.?);
    }
}

const Listing = struct {
    ids: []const u32,
    height: f32 = 320,
    builds: u32 = 0,
    built: usize = 0,
    clicked: ?u32 = null,
    /// How far the area around the list has moved.
    outer: f64 = 0,

    fn step(self: *Listing, host: *Host, event: ui_mod.Event) !void {
        self.builds = 0;
        try host.begin(.{ .width = 300, .height = self.height }, event);
        while (try host.next()) |ui| {
            self.builds += 1;
            self.built = 0;
            const around = ui.begin("outer", .box, .{ .flex = 1 });
            defer _ = ui.scrolled(around, &self.outer, 50);
            defer ui.end();
            const rows = w.list(ui, "walls", .{ .name = "Walls", .count = self.ids.len, .row_height = 32 });
            defer rows.close();
            for (rows.first..rows.end) |i| {
                self.built += 1;
                _ = rows.row(self.ids[i], i);
                defer ui.end();
                if (w.button(ui, "pick", .{ .label = "Pick" })) self.clicked = self.ids[i];
            }
        }
        const f = try host.finish();
        try t.expectEqual(@as(usize, 0), f.issues.items.len);
        try t.expect(!host.ui.used or host.handled);
    }

    /// The rows cover the whole window, or all of them are there.
    fn check(self: *Listing, host: *Host) !struct { first: usize, top: f32 } {
        const nodes = (try host.frame.?.snapshot()).nodes;
        const box = semantics.find(nodes, .list, "Walls").?.bounds;
        try t.expectEqual(self.height, box.height);
        var top: f32 = std.math.floatMax(f32);
        var bottom: f32 = 0;
        var first: usize = 0;
        var count: usize = 0;
        for (nodes) |n| if (n.role == .listitem) {
            if (count == 0) first = n.collection.?.position - 1;
            try t.expectEqual(first + count + 1, n.collection.?.position);
            try t.expectEqual(self.ids.len, n.collection.?.size);
            top = @min(top, n.bounds.y);
            bottom = @max(bottom, n.bounds.y + n.bounds.height);
            count += 1;
        };
        try t.expectEqual(self.built, count);
        try t.expect(top <= 0 and (bottom >= self.height or first + count == self.ids.len));
        try t.expect(count <= @as(usize, @intFromFloat(self.height / 32)) + 6);
        return .{ .first = first, .top = top };
    }
};

test "a list builds the rows on screen, from the first frame and after a resize" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var ids: [10_000]u32 = undefined;
    for (&ids, 0..) |*id, i| id.* = @intCast(i + 100);
    var app: Listing = .{ .ids = &ids };
    try app.step(&host, .none);
    try t.expectEqual(@as(u32, 2), app.builds);
    try t.expectEqual(@as(usize, 0), (try app.check(&host)).first);
    try app.step(&host, .none);
    try t.expectEqual(@as(u32, 1), app.builds);
    app.height = 640;
    try app.step(&host, .none);
    _ = try app.check(&host);

    // Scroll anywhere, including past both ends. Every frame is complete.
    _ = try app.step(&host, .{ .input = .{ .input = .{ .kind = .pointer_move, .x = 50, .y = 50 } } });
    var random = std.Random.DefaultPrng.init(1);
    for (0..300) |i| {
        if (i % 20 == 0) app.height = 200 + random.random().float(f32) * 500;
        app.height = @round(app.height);
        const far: f32 = if (i % 7 == 0) 1e6 else 300;
        try app.step(&host, .{ .scroll = .{ 0, (random.random().float(f32) - 0.5) * far } });
        try t.expect(app.builds <= 3);
        _ = try app.check(&host);
    }
    // A shorter list ends at its last row.
    try app.step(&host, .{ .scroll = .{ 0, 1e9 } });
    app.ids = ids[0..5];
    try app.step(&host, .none);
    try t.expectEqual(@as(usize, 5), app.built);
    _ = try app.check(&host);
    app.ids = &.{};
    try app.step(&host, .none);
}

test "a list follows the focus and keeps it with its item" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var ids: [100]u32 = undefined;
    for (&ids, 0..) |*id, i| id.* = @intCast(i + 100);
    var app: Listing = .{ .ids = &ids };
    try app.step(&host, .none);
    // Tab goes through rows that were not built at first.
    for (0..40) |_| try app.step(&host, press("Tab"));
    const seen = try app.check(&host);
    try t.expect(seen.first > 20);
    try app.step(&host, press("Enter"));
    const at = app.clicked.?;
    try t.expect(at >= 100 + 35 and at <= 100 + 40);
    // Its row moves up by one place, and Enter still picks the same item.
    app.ids = ids[1..];
    try app.step(&host, .none);
    app.clicked = null;
    try app.step(&host, press("Enter"));
    try t.expectEqual(at, app.clicked.?);
    // When the row scrolls away the list keeps the focus, so keys still work.
    try app.step(&host, press("PageDown"));
    try app.step(&host, press("PageDown"));
    try app.step(&host, press("PageDown"));
    try app.step(&host, .none);
    const list = semantics.find((try host.frame.?.snapshot()).nodes, .list, "Walls").?;
    try t.expectEqual(@as(?u32, list.id), host.viewer.core.focus_node);
    try t.expect((try app.check(&host)).first > seen.first + 20);
}

test "an area scrolls only when the one inside it cannot" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var ids: [100]u32 = undefined;
    for (&ids, 0..) |*id, i| id.* = @intCast(i);
    var app: Listing = .{ .ids = &ids };
    try app.step(&host, .none);
    // Nothing moves until the pointer is over it.
    try app.step(&host, .{ .scroll = .{ 0, 64 } });
    try t.expectEqual(@as(usize, 0), (try app.check(&host)).first);
    try t.expect(!host.handled);
    try app.step(&host, .{ .input = .{ .input = .{ .kind = .pointer_move, .x = 50, .y = 50 } } });
    try app.step(&host, .{ .scroll = .{ 0, 320 } });
    try t.expect(host.handled);
    try t.expectEqual(@as(usize, 8), (try app.check(&host)).first);
    try t.expectEqual(@as(f64, 0), app.outer);
    try app.step(&host, .{ .scroll = .{ 0, 1e6 } });
    try t.expectEqual(@as(f64, 0), app.outer);
    try app.step(&host, .{ .scroll = .{ 0, 30 } });
    try t.expectEqual(@as(f64, 30), app.outer);
}

test "elements share a look until one of them changes its own" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    try host.begin(.{ .width = 300, .height = 200 }, .none);
    while (try host.next()) |ui| {
        var nodes: [3]*types.RenderNode = undefined;
        for (&nodes, 0..) |*n, i| n.* = w.buttonNode(ui, i, .{ .label = "Go" });
        try t.expectEqual(nodes[0].look, nodes[1].look);
        const radius = nodes[0].look.border_radius;
        ui.look(nodes[1]).border_radius = 99;
        ui.look(nodes[1]).gap = 3;
        try t.expectEqual(@as(?f32, 99), nodes[1].look.border_radius);
        try t.expectEqual(radius, nodes[0].look.border_radius);
        try t.expectEqual(nodes[0].look, nodes[2].look);
        ui.extra(nodes[2]).alt_text = "only here";
        try t.expect(nodes[0].extra.alt_text == null);
    }
    _ = try host.finish();
}

test "merged properties reach their part and leave the others" {
    var node = try types.RenderNode.init(t.allocator, 1, .box, .{ .gap = 4, .name = "a" });
    defer node.deinit();
    try node.merge(&.{ .color = .{ .slot = 2 }, .action = "go", .alt_text = "x" });
    try t.expectEqual(@as(?f32, 4), node.look.gap);
    try t.expectEqual(@as(u32, 2), node.look.color.?.slot);
    try t.expectEqualStrings("a", node.props.name.?);
    try t.expectEqualStrings("go", node.props.action.?);
    try t.expectEqualStrings("x", node.extra.alt_text.?);
    // Nothing to set means nothing to allocate.
    var plain = try types.RenderNode.init(t.failing_allocator, 1, .box, .{ .name = "a" });
    defer plain.deinit();
    try t.expectEqual(&types.no_look, plain.look);
}
