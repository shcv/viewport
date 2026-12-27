const std = @import("std");
const t = std.testing;
const types = @import("../core/types.zig");
const ui_mod = @import("ui.zig");
const files = ui_mod.files;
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
        if (app.drawing) app.surface = ui.add("plan", .canvas, .{ .width = .{ .number = 100 }, .height = .{ .number = 100 } }).id;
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
                    kids[kids.len - 1].props.rules = rules;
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
        ui.extra(nodes[2]).text_alt = "only here";
        try t.expect(nodes[0].extra.text_alt == null);
    }
    _ = try host.finish();
}

test "merged properties reach their part and leave the others" {
    var node = try types.RenderNode.init(t.allocator, 1, .box, .{ .gap = 4, .name = "a" });
    defer node.deinit();
    try node.merge(&.{ .color = .{ .slot = 2 }, .action = "go", .text_alt = "x" });
    try t.expectEqual(@as(?f32, 4), node.look.gap);
    try t.expectEqual(@as(u32, 2), node.look.color.?.slot);
    try t.expectEqualStrings("a", node.props.name.?);
    try t.expectEqualStrings("go", node.props.action.?);
    try t.expectEqualStrings("x", node.extra.text_alt.?);
    // Nothing to set means nothing to allocate.
    var plain = try types.RenderNode.init(t.failing_allocator, 1, .box, .{ .name = "a" });
    defer plain.deinit();
    try t.expectEqual(&types.no_look, plain.look);
}

const Reach = struct {
    offset: f64 = 0,
    saved: u32 = 0,
    letters: u32 = 0,
    removed: u32 = 0,
    asked: ?usize = null,
    boxed: u32 = 0,
    open: bool = false,
    title: []const u8 = "",
    area: u32 = 0,
    card: u32 = 0,
    field: u32 = 0,

    const items = [_]w.Item{ .{ .label = "Rename" }, .{ .label = "Remove", .shortcut = "Delete" } };

    fn build(self: *Reach, ui: *Ui) void {
        self.field = w.fieldNode(ui, "title", .{ .name = "Title", .value = self.title }).id;
        const area = ui.begin("area", .scroll, .{ .height = .{ .number = 200 } });
        self.area = area.id;
        area.props.scroll_top = @floatCast(self.offset);
        ui.look(ui.add(null, .box, .{})).height = .{ .number = 1000 };
        ui.end();
        if (ui.scrolled(area, &self.offset, 800)) area.props.scroll_top = @floatCast(self.offset);
        {
            const card = ui.begin("card", .box, .{ .height = .{ .number = 60 } });
            defer ui.end();
            self.card = card.id;
            if (w.button(ui, "inner", .{ .label = "Inner" })) self.boxed += 1;
            if (w.contextMenu(ui, card, "Card", &items)) |i| {
                self.asked = i;
                if (i == 1) self.removed += 1;
            }
        }
        if (self.open) {
            const box = w.dialog(ui, "box", "Box", 200);
            defer ui.end();
            _ = w.button(ui, "ok", .{ .label = "OK" });
            if (ui.shortcut("mod+b")) self.boxed += 1;
            if (ui.dismissed(box)) self.open = false;
        }
        if (w.button(ui, "save", .{ .label = "Save", .shortcut = "mod+s" })) self.saved += 1;
        if (ui.shortcut("n")) self.letters += 1;
        if (ui.shortcut("?")) self.letters += 10;
    }

    fn step(self: *Reach, host: *Host, event: ui_mod.Event) !void {
        try host.begin(.{ .width = 300, .height = 500 }, event);
        while (try host.next()) |ui| self.build(ui);
        _ = try host.finish();
    }

    fn pointer(self: *Reach, host: *Host, kind: types.InputKind, x: f32, y: f32) !void {
        try self.step(host, .{ .input = .{ .input = .{ .kind = kind, .x = x, .y = y } } });
    }

    fn key(self: *Reach, host: *Host, name: []const u8, modifiers: u32) !void {
        try self.step(host, .{ .input = .{ .input = .{ .kind = .key, .key_name = name, .phase = .press, .modifiers = modifiers } } });
    }
};

test "a scroll bar can be dragged, and keeps its grip" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: Reach = .{};
    try app.step(&host, .none);
    const r = host.frame.?.bounds(app.area).?;
    const x = r.x + r.width - 4;
    try app.pointer(&host, .pointer_down, x, r.y + 12);
    try t.expect(host.handled);
    try t.expectEqual(0, app.offset);
    try app.pointer(&host, .pointer_move, x - 100, r.y + 12 + 78);
    try t.expectApproxEqAbs(@as(f64, 400), app.offset, 8);
    try app.pointer(&host, .pointer_move, x, r.y + 900);
    try t.expectEqual(800, app.offset);
    try app.pointer(&host, .pointer_move, x, r.y - 900);
    try t.expectEqual(0, app.offset);
    try app.pointer(&host, .pointer_up, x, r.y + 12);
    try app.pointer(&host, .pointer_move, x, r.y + 90);
    try t.expectEqual(0, app.offset);
    // Beside it, a press is an ordinary one.
    try app.pointer(&host, .pointer_down, r.x + 20, r.y + 12);
    try t.expect(host.bar == null);
}

test "a menu opens where the user asks for it" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: Reach = .{};
    try app.step(&host, .none);
    const r = host.frame.?.bounds(app.card).?;
    try app.step(&host, .{ .menu = .{ .at = .{ r.x + 50, r.y + 20 } } });
    try t.expect(host.handled);
    const menu = semantics.find((try host.frame.?.snapshot()).nodes, .menu, "Card").?;
    try t.expectEqual([2]f32{ r.x + 50, r.y + 20 }, [2]f32{ menu.bounds.x, menu.bounds.y });
    try app.key(&host, "ArrowDown", 0);
    try app.key(&host, "Enter", 0);
    try t.expectEqual(1, app.asked);
    try t.expectEqual(1, app.removed);
    try t.expectEqual(1, host.frame.?.layers.items.len);
    // Nobody has a menu for this.
    try app.step(&host, .{ .menu = .{ .at = .{ 5, 100 } } });
    try t.expect(!host.handled);
    // By keyboard, and its shortcut without opening it.
    const inner = semantics.find((try host.frame.?.snapshot()).nodes, .button, "Inner").?;
    try app.step(&host, .{ .input = .{ .input = .{ .kind = .focus, .target = inner.id } } });
    try app.key(&host, "Delete", 0);
    try t.expectEqual(2, app.removed);
    try app.key(&host, "F10", types.Modifiers.shift);
    try t.expectEqual(2, host.frame.?.layers.items.len);
    try app.key(&host, "Escape", 0);
    try t.expectEqual(1, host.frame.?.layers.items.len);
    try t.expectEqual(inner.id, host.viewer.core.focus_node);
}

test "shortcuts know about fields and dialogs" {
    const M = types.Modifiers;
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: Reach = .{};
    try app.step(&host, .none);
    try app.key(&host, "s", M.control);
    try app.key(&host, "S", M.meta);
    try t.expectEqual(1, app.saved);
    host.keys.main = .command;
    try app.key(&host, "S", M.meta);
    try app.key(&host, "s", M.control);
    host.keys.main = null;
    try t.expectEqual(2, app.saved);
    try app.key(&host, "s", M.control | M.shift);
    try app.key(&host, "s", 0);
    try t.expectEqual(2, app.saved);
    try app.key(&host, "n", 0);
    try app.key(&host, "?", M.shift);
    try t.expectEqual(11, app.letters);
    // Letters are text in a field. Others still work there.
    try app.step(&host, .{ .input = .{ .input = .{ .kind = .focus, .target = app.field } } });
    try app.key(&host, "n", 0);
    try app.key(&host, "s", M.control);
    try t.expectEqual(11, app.letters);
    try t.expectEqual(3, app.saved);
    // A dialog keeps the page's from working.
    app.open = true;
    try app.step(&host, .none);
    try app.key(&host, "s", M.control);
    try app.key(&host, "b", M.control);
    try t.expectEqual(3, app.saved);
    try t.expectEqual(1, app.boxed);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    host.ui.arena = arena.allocator();
    try t.expectEqualStrings("Ctrl+Shift+Z", w.keysLabel(&host.ui, "mod+shift+z"));
    try t.expectEqualStrings("Ctrl++", w.keysLabel(&host.ui, "mod++"));
}

test "a keymap gives commands other keys, also several in a row" {
    const M = types.Modifiers;
    const Editor = struct {
        field: u32 = 0,
        text: [64]u8 = undefined,
        len: usize = 0,
        saved: u32 = 0,
        made: u32 = 0,
        zoomed: u32 = 0,

        fn build(self: *@This(), ui: *Ui) void {
            const field = w.fieldNode(ui, "title", .{ .name = "Title", .value = self.text[0..self.len] });
            self.field = field.id;
            if (ui.edited(field)) |new| {
                self.len = new.len;
                @memcpy(self.text[0..new.len], new);
            }
            if (w.button(ui, "save", .{ .label = "Save", .action = "file.save", .shortcut = "mod+s" })) self.saved += 1;
            if (w.menu(ui, "file", .{ .label = "File" }, &.{.{ .label = "New", .action = "file.new", .shortcut = "mod+n" }})) |_| self.made += 1;
            if (ui.command("view.zoom", "mod+k z")) self.zoomed += 1;
        }

        fn key(self: *@This(), host: *Host, name: []const u8, modifiers: u32) !void {
            try host.begin(.{ .width = 300, .height = 300 }, .{ .input = .{ .input = .{ .kind = .key, .key_name = name, .phase = .press, .modifiers = modifiers } } });
            while (try host.next()) |ui| self.build(ui);
            _ = try host.finish();
        }
    };
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: Editor = .{};
    try app.key(&host, "Shift", M.shift);
    try host.begin(.{ .width = 300, .height = 300 }, .{ .input = .{ .input = .{ .kind = .focus, .target = app.field } } });
    while (try host.next()) |ui| app.build(ui);
    _ = try host.finish();

    // A suggested sequence, and what follows its start is not typed.
    try app.key(&host, "k", M.control);
    try t.expect(host.handled);
    try t.expectEqual(1, host.prefix.len);
    try app.key(&host, "Control", M.control);
    try app.key(&host, "z", 0);
    try t.expect(host.handled);
    try t.expectEqual(1, app.zoomed);
    try app.key(&host, "k", M.control);
    try app.key(&host, "q", 0);
    try t.expect(host.handled);
    try t.expectEqual(0, host.prefix.len);
    try app.key(&host, "z", 0);
    try t.expectEqual(1, app.zoomed);

    const user = [_]ui_mod.keys.Binding{
        .{ .keys = "ctrl+x ctrl+s", .command = "file.save" },
        .{ .keys = "ctrl+n" },
        .{ .keys = "ctrl+b", .command = "file.new" },
        .{ .keys = "v", .command = "view.zoom" },
    };
    host.keys.layers = &.{&user};
    try app.key(&host, "x", M.control);
    try app.key(&host, "s", M.control);
    try app.key(&host, "s", M.control);
    try t.expectEqual(2, app.saved);
    try app.key(&host, "n", M.control);
    try t.expect(!host.handled);
    try t.expectEqual(0, app.made);
    // The menu is closed.
    try app.key(&host, "b", M.control);
    try t.expectEqual(1, app.made);
    // It is text in a field, and a command elsewhere.
    try app.key(&host, "v", 0);
    try t.expectEqual(1, app.zoomed);
    try host.begin(.{ .width = 300, .height = 300 }, .{ .input = .{ .input = .{ .kind = .blur } } });
    while (try host.next()) |ui| app.build(ui);
    _ = try host.finish();
    try app.key(&host, "v", 0);
    try t.expectEqual(2, app.zoomed);

    const want = [_]struct { []const u8, []const u8 }{ .{ "file.save", "ctrl+x ctrl+s" }, .{ "file.new", "ctrl+b" }, .{ "view.zoom", "v" } };
    try t.expectEqual(want.len, host.commands.items.len);
    for (want, host.commands.items) |x, got| {
        try t.expectEqualStrings(x[0], got.name);
        try t.expectEqualStrings(x[1], got.keys.?);
    }
    const save = semantics.find((try host.frame.?.snapshot()).nodes, .button, "Save").?;
    try t.expectEqualStrings("Ctrl+X Ctrl+S", save.description.?);
}

test "areas get the wheel and pinches, and keys on screen type into the field" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var buffer: [32]u8 = undefined;
    var text: []const u8 = "";
    var zoom: f32 = 1;
    var turned: f32 = 0;
    var share: f32 = 50;
    var focus: u32 = 0;
    const steps = [_]ui_mod.Message{
        .{ .kind = "layout" },
        .{ .kind = "move", .x = 200, .y = 200 },
        .{ .kind = "scroll", .y = 30 },
        .{ .kind = "gesture", .x = 200, .y = 200, .zoom = 2 },
        .{ .kind = "down", .x = 20, .y = 10 },
        .{ .kind = "text", .text = "8" },
        .{ .kind = "action", .text = "feet" },
        .{ .kind = "action", .text = "all" },
        .{ .kind = "text", .text = "9" },
        .{ .kind = "key", .text = "Enter" },
    };
    for (steps, 0..) |step, i| {
        try host.begin(.{ .width = 300, .height = 300 }, try host.read(step));
        while (try host.next()) |ui| {
            const field = w.fieldNode(ui, "field", .{ .name = "Height", .value = text });
            if (ui.edited(field)) |s| {
                @memcpy(buffer[0..s.len], s);
                text = buffer[0..s.len];
            }
            if (ui.submitted(field)) ui.blur();
            focus = field.id;
            const key = w.buttonNode(ui, "feet", .{ .label = "Feet", .action = "feet" });
            if (ui.clicked(key)) ui.insert("' ");
            if (w.button(ui, "all", .{ .label = "All", .action = "all" })) ui.selectAll();
            _ = ui.begin("parts", .box, .{ .direction = .row, .flex = 1 });
            defer ui.end();
            ui.look(ui.add("one", .box, .{})).flex = share;
            if (w.splitter(ui, "between", .{ .name = "Parts", .percent = share })) |v| share = v;
            const area = ui.add("map", .canvas, .{});
            ui.look(area).flex = 100 - share;
            if (ui.wheel(area)) |by| turned += by[1];
            if (ui.pinched(area)) |p| zoom *= p.zoom;
        }
        _ = try host.finish();
        const now = host.viewer.core.focus_node;
        if (i == 2) try t.expectEqual(30, turned);
        if (i == 3) try t.expectEqual(2, zoom);
        if (i == 6) try t.expectEqualStrings("8' ", text);
        if (i == 8) try t.expectEqualStrings("9", text);
        if (i > 3 and i < 9) try t.expectEqual(focus, now);
        if (i == 9) try t.expectEqual(null, now);
    }
}

test "what has the focus stays in view when the window shrinks" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var field: u32 = 0;
    for ([_]f32{ 600, 600, 200 }, 0..) |height, i| {
        try host.begin(.{ .width = 300, .height = height }, if (i == 1) try host.read(.{ .kind = "focus", .target = field }) else .none);
        while (try host.next()) |ui| {
            const area = w.area(ui, "area", 8);
            for (0..12) |n| {
                const node = w.fieldNode(ui, n, .{ .name = "Field" });
                if (n == 10) field = node.id;
            }
            area.end();
        }
        const f = try host.finish();
        const r = f.bounds(field).?;
        try t.expect(r.y >= 0 and r.y + r.height <= height);
    }
}

test "actions without an element, keys held down, and drags the app ends" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var asked: u32 = 0;
    var repeats: u32 = 0;
    var held = false;
    var open = false;
    var stop = false;
    var saves: u32 = 0;
    const steps = [_]ui_mod.Message{
        .{ .kind = "layout" },
        .{ .kind = "action", .text = "hidden" },
        .{ .kind = "down", .x = 20, .y = 100 },
        .{ .kind = "move", .x = 40, .y = 100 },
        .{ .kind = "move", .x = 60, .y = 100 },
        .{ .kind = "up", .x = 60, .y = 100 },
        .{ .kind = "key", .text = "s", .modifiers = types.Modifiers.control },
        .{ .kind = "repeat", .text = "x" },
        .{ .kind = "layout" },
        .{ .kind = "action", .text = "hidden" }, // Behind the dialog.
    };
    for (steps, 0..) |step, i| {
        stop = i == 4;
        open = i >= 8;
        try host.begin(.{ .width = 300, .height = 300 }, try host.read(step));
        while (try host.next()) |ui| {
            if (ui.asked()) |name| {
                try t.expectEqualStrings("hidden", name);
                asked += 1;
            }
            if (ui.repeated()) repeats += 1;
            if (w.button(ui, "save", .{ .label = "Save", .shortcut = "mod+s", .disabled = true })) saves += 1;
            // The disabled button has these keys, so this must not get them.
            if (ui.shortcut("mod+s")) saves += 1;
            const area = ui.add("area", .canvas, .{ .flex = 1 });
            _ = ui.dragged(area);
            if (stop) ui.release();
            held = ui.held(area);
            if (open) {
                _ = w.dialog(ui, "ask", "Sure?", 200);
                ui.end();
            }
        }
        _ = try host.finish();
        switch (i) {
            1 => try t.expectEqual(1, asked),
            2, 3 => try t.expect(held),
            4, 5 => try t.expect(!held),
            else => {},
        }
    }
    try t.expectEqual(1, asked);
    try t.expectEqual(0, saves);
    try t.expectEqual(1, repeats);
}

test "files are asked for by name, and the window waits before it closes" {
    const Asker = struct {
        got: ?files.Answer = null,
        name: [40]u8 = undefined,
        dirty: bool = false,
        asks: usize = 0,
        fn step(app: *@This(), host: *Host, event: ui_mod.Event, what: enum { open, save, none }) !void {
            try host.begin(.{ .width = 300, .height = 200 }, event);
            var first = true;
            while (try host.next()) |ui| {
                if (first) switch (what) {
                    .open => ui.openFile("drawing", .{ .kinds = &.{.{ .name = "Drawings", .extensions = &.{ "svg", "txt" } }}, .many = true }),
                    .save => ui.saveFile("copy", .{ .data = "some\x00bytes", .name = "a.svg", .place = "/tmp/b.svg" }),
                    .none => {},
                };
                first = false;
                _ = ui.fileAnswer("other");
                for ([_][]const u8{ "drawing", "copy" }) |name| if (ui.fileAnswer(name)) |answer| {
                    app.got = answer;
                    if (answer == .file) app.got.?.file.name = try std.fmt.bufPrint(&app.name, "{s}", .{answer.file.name});
                };
                if (app.dirty) ui.unsaved();
                if (ui.closeAsked()) {
                    app.asks += 1;
                    ui.close();
                }
            }
            _ = try host.finish();
        }
    };
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: Asker = .{};
    try app.step(&host, .none, .none);
    // A host that cannot do it says so at once.
    try app.step(&host, .none, .open);
    try t.expect(app.got.? == .failed);
    host.files.able = true;
    app.got = null;
    try app.step(&host, .none, .open);
    try t.expectEqual(null, app.got);
    try t.expectEqual(1, host.files.requests.items.len);
    const id = host.files.requests.items[0].id;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const state = try host.state(arena.allocator(), &host.frame.?);
    try t.expect(std.mem.indexOf(u8, state, "\"what\":\"open\"") != null and std.mem.indexOf(u8, state, "[\"svg\",\"txt\"]") != null);
    // Other things happen while the user chooses.
    try app.step(&host, .none, .save);
    try t.expectEqualStrings("some\x00bytes", host.files.data.items);
    const other = host.files.requests.items[0].id;
    try app.step(&host, try host.read(.{ .kind = "file", .target = id, .text = "/home/me/one.svg", .data = "<svg/>", .b = 1 }), .none);
    try t.expectEqual(0, host.files.requests.items.len);
    try t.expectEqualStrings("one.svg", app.got.?.file.name);
    try t.expect(!app.got.?.file.last and host.handled);
    try app.step(&host, try host.read(.{ .kind = "file", .target = id, .text = "C:\\my\\two.svg" }), .none);
    try t.expectEqualStrings("two.svg", app.got.?.file.name);
    // A name alone is no place to save to.
    try app.step(&host, try host.read(.{ .kind = "file", .target = other, .text = "a.svg" }), .none);
    try t.expectEqualStrings("", app.got.?.file.place);
    app.got = null;
    try app.step(&host, try host.read(.{ .kind = "file", .target = other, .a = 1 }), .none);
    try t.expectEqual(null, app.got); // Answered already.
    try t.expect(!host.unsaved);
    app.dirty = true;
    try app.step(&host, .close, .none);
    try t.expect(host.unsaved and app.asks == 1);
    try t.expect(host.files.requests.items[0].what == .close);
}

test "a style changes how controls look, for as long as it is set, and not what they do" {
    const styles = @import("style.zig");
    const Finish = struct {
        var labels: usize = 0;
        fn finish(ui: *Ui, node: *ui_mod.Node, part: styles.Part) void {
            _ = ui;
            if (part == .button_label and node.props.content != null) labels += 1;
        }
    };
    var mine: styles.Style = .make(.{ .height = 50, .corner = 0 });
    mine.look(.button_label).weight = .bold;
    mine.finish = Finish.finish;
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var pressed: usize = 0;
    var nodes: [3]u32 = undefined;
    for (0..2) |i| {
        const at = if (host.frame) |f| f.bounds(nodes[1]).? else types.ComputedLayout{};
        try host.begin(.{ .width = 400, .height = 500 }, if (i == 0) .none else .{ .action = "go" });
        while (try host.next()) |ui| {
            _ = w.button(ui, "before", .{ .label = "Before", .size = .{ .width = 77 } });
            nodes[0] = ui.last().id;
            ui.style = &mine;
            if (w.button(ui, "mine", .{ .label = "Mine", .action = "go" })) pressed += 1;
            nodes[1] = ui.last().id;
            ui.style = &styles.standard;
            _ = w.button(ui, "icon", .{ .label = "Icon", .icon = .plus, .icon_only = true });
            nodes[2] = ui.last().id;
        }
        const f = try host.finish();
        try t.expectEqual(77, f.bounds(nodes[0]).?.width);
        try t.expectEqual(32, f.bounds(nodes[0]).?.height);
        try t.expectEqual(50, f.bounds(nodes[1]).?.height);
        try t.expectEqual(32, f.bounds(nodes[2]).?.width);
        try t.expectEqual(0, f.tree.node_index.get(nodes[1]).?.look.border_radius.?);
        if (i == 1) try t.expectEqual(50, at.height);
    }
    try t.expect(pressed == 1 and Finish.labels > 0);
}

test "an app's colors go below the user's, and by day and night" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    const v = &host.viewer;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const accent = @intFromEnum(@import("../core/slots.zig").TokenSlot.accent);
    const now = struct {
        fn now(viewer: anytype, a: std.mem.Allocator, slot: u32) ![]const u8 {
            return (try viewer.core.slots.resolve(a, slot, &.{})).string;
        }
    }.now;
    const plain = try arena.allocator().dupe(u8, try now(v, arena.allocator(), accent));
    try v.setColors(.{ .light = &.{.{ .accent, "#112233" }}, .dark = &.{.{ .accent, "#445566" }} });
    try t.expectEqualStrings("#112233", try now(v, arena.allocator(), accent));
    try v.setDark(true);
    try t.expectEqualStrings("#445566", try now(v, arena.allocator(), accent));
    var changed = try v.core.setUserOverride(accent, .{ .string = "#ffffff" });
    changed.deinit();
    try t.expectEqualStrings("#ffffff", try now(v, arena.allocator(), accent));
    changed = try v.core.setUserOverride(accent, null);
    changed.deinit();
    try v.setDark(false);
    try v.setColors(.{});
    try t.expectEqualStrings(plain, try now(v, arena.allocator(), accent));
}

/// Rows that only look different under the pointer, one that asks, and areas
/// to drag, to draw on and to point at.
const Motion = struct {
    builds: u32 = 0,
    inside: bool = false,
    at: ?[2]f32 = null,
    by: ?[2]f32 = null,
    rate: f32 = 0,
    line: std.ArrayList(ui_mod.Trail.Point) = .empty,

    fn step(m: *Motion, host: *Host, time: f64, message: ui_mod.Message) !u32 {
        const before = m.builds;
        try host.begin(.{ .width = 300, .height = 500, .time = time }, try host.read(message));
        while (try host.next()) |ui| {
            m.builds += 1;
            _ = w.button(ui, "plain", .{ .label = "Plain" });
            for ([_][]const u8{ "asks", "drag", "draw", "point" }) |key| {
                const n = ui.add(key, .canvas, .{ .height = .{ .number = 100 }, .interactive = .focusable });
                switch (key[1]) {
                    's' => m.inside = ui.hovered(n),
                    'o' => m.at = ui.pointerIn(n),
                    else => if (key[2] == 'a' and key[3] == 'g') {
                        if (ui.dragged(n)) |by| m.by = by;
                    } else for (ui.stroke(n, .{ .rate = m.rate })) |p| try m.line.append(t.allocator, p),
                }
            }
        }
        const f = try host.finish();
        if (!host.same) _ = try f.drawList(1);
        return m.builds - before;
    }
};

test "motion runs the app only for what it asked" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var m: Motion = .{};
    defer m.line.deinit(t.allocator);
    _ = try m.step(&host, 1, .{ .kind = "layout" });
    const root = host.frame.?.tree.root.?;
    const top = root.children.items[1].computed_layout.?.y;
    const button = root.children.items[0].computed_layout.?;
    // Another color, but nothing for the app.
    try t.expectEqual(0, try m.step(&host, 2, .{ .kind = "move", .x = button.x + 5, .y = button.y + 5 }));
    try t.expect(host.replayed and !host.same and host.viewer.core.hover_node == root.children.items[0].id);
    // What it says then is what it would work out afresh.
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try host.state(a, &host.frame.?);
    try t.expect(host.said.pass == host.shown);
    const kept = try host.state(a, &host.frame.?);
    host.said.pass = 0;
    try t.expectEqualStrings(try host.state(a, &host.frame.?), kept);
    // Nothing at all, once the color has changed.
    try t.expectEqual(0, try m.step(&host, 500, .{ .kind = "frame" }));
    try t.expectEqual(0, try m.step(&host, 501, .{ .kind = "move", .x = button.x + 7, .y = button.y + 5 }));
    try t.expect(host.same);
    // Going in and out, and not in between.
    try t.expect(try m.step(&host, 604, .{ .kind = "move", .x = 20, .y = top + 50 }) > 0);
    try t.expect(m.inside and !host.same);
    try t.expectEqual(0, try m.step(&host, 605, .{ .kind = "move", .x = 30, .y = top + 50 }));
    try t.expect(try m.step(&host, 606, .{ .kind = "move", .x = 30, .y = top + 150 }) > 0);
    try t.expect(!m.inside);
    // Every step over the one that asks where, and once when it leaves.
    for ([_]f32{ 20, 30, -5 }, [_]?f32{ 20, 30, null }) |x, want| {
        try t.expect(try m.step(&host, 607, .{ .kind = "move", .x = x, .y = top + 350 }) > 0);
        try t.expectEqual(want, if (m.at) |p| p[0] else null);
    }
    // A drag, also outside.
    _ = try m.step(&host, 608, .{ .kind = "down", .x = 20, .y = top + 150 });
    try t.expect(try m.step(&host, 609, .{ .kind = "move", .x = 90, .y = 5 }) > 0);
    try t.expectEqual(70, m.by.?[0]);
    _ = try m.step(&host, 610, .{ .kind = "up", .x = 90, .y = 5 });
    // A press on what does not follow it.
    _ = try m.step(&host, 611, .{ .kind = "down", .x = 20, .y = top + 50 });
    try t.expectEqual(0, try m.step(&host, 612, .{ .kind = "move", .x = 22, .y = top + 50 }));
    _ = try m.step(&host, 613, .{ .kind = "up", .x = 22, .y = top + 50 });
}

test "a stroke has the points between frames, as many as asked for" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var m: Motion = .{};
    defer m.line.deinit(t.allocator);
    const points = [_][3]f32{ .{ 1, 1, 6 }, .{ 2, 2, 4 }, .{ 3, 3, 2 }, .{ 4, 4, 0 } };
    for ([_]f32{ 0, 250 }, [_]usize{ 5, 4 }) |rate, count| {
        m.rate = rate;
        m.line.clearRetainingCapacity();
        _ = try m.step(&host, 90, .{ .kind = "layout" });
        const y = host.frame.?.tree.root.?.children.items[3].computed_layout.?.y;
        try t.expect(!host.trailing());
        _ = try m.step(&host, 100, .{ .kind = "down", .x = 10, .y = y + 10 });
        try t.expect(host.trailing());
        try t.expectEqual(1, m.line.items.len);
        try t.expectEqual([2]f32{ 10, 10 }, m.line.items[0].at);
        _ = try m.step(&host, 110, .{ .kind = "move", .x = 4, .y = 4, .data = std.mem.sliceAsBytes(&points) });
        // Too soon for the slower rate, but the end is never lost.
        const soon = try m.step(&host, 111, .{ .kind = "move", .x = 5, .y = y + 5 });
        try t.expectEqual(rate == 0, soon > 0);
        _ = try m.step(&host, 112, .{ .kind = "up", .x = 5, .y = y + 5 });
        try t.expect(!host.trailing());
        try t.expectEqual(count + 1 - @as(usize, if (rate == 0) 0 else 1), m.line.items.len);
        try t.expectEqual([2]f32{ 5, 5 }, m.line.items[m.line.items.len - 1].at);
        for (m.line.items[1..], m.line.items[0 .. m.line.items.len - 1]) |p, q| try t.expect(p.time > q.time);
    }
    try t.expectError(error.InvalidPoint, host.read(.{ .kind = "move", .data = "abc" }));
}

test "an element can take all keys, and what they type" {
    const Terminal = struct {
        got: std.ArrayList(u8) = .empty,
        asked: u32 = 0,
        taking: bool = true,
        id: u32 = 0,

        fn step(app: *@This(), host: *Host, event: ui_mod.Event) !void {
            try host.begin(.{ .width = 300, .height = 200 }, event);
            while (try host.next()) |ui| {
                _ = w.button(ui, "before", .{ .label = "Before" });
                const area = ui.add("area", .canvas, .{ .width = .{ .number = 100 }, .height = .{ .number = 50 }, .interactive = .focusable });
                area.props.flags = .{ .keys = app.taking };
                app.id = area.id;
                if (ui.shortcut("ctrl+shift+c")) {
                    app.asked += 1;
                    ui.copy("chosen");
                }
                if (ui.keystroke(area)) |k| try app.got.print(t.allocator, "{s}:{s}:{d}:{s}{s} ", .{ k.key, k.text, k.plain, @tagName(k.phase), if (k.pasted) ":pasted" else "" });
                ui.caret(.{ .x = 5, .y = 6, .width = 1, .height = 12 });
                _ = w.button(ui, "after", .{ .label = "After" });
            }
            _ = try host.finish();
        }

        fn expect(app: *@This(), wanted: []const u8) !void {
            try t.expectEqualStrings(wanted, app.got.items);
            app.got.clearRetainingCapacity();
        }
    };
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: Terminal = .{};
    defer app.got.deinit(t.allocator);
    try app.step(&host, .none);
    // Without the focus it gets nothing.
    try app.step(&host, try host.read(.{ .kind = "key", .text = "a", .data = "a" }));
    try app.expect("");
    try app.step(&host, try host.read(.{ .kind = "focus", .target = app.id }));
    const Mod = types.Modifiers;
    try app.step(&host, try host.read(.{ .kind = "key", .text = "Tab" }));
    try t.expectEqual(app.id, host.viewer.core.focus_node.?);
    try app.step(&host, try host.read(.{ .kind = "repeat", .text = "Enter" }));
    try app.step(&host, try host.read(.{ .kind = "key", .text = "C", .a = 'c', .modifiers = Mod.control }));
    try app.step(&host, try host.read(.{ .kind = "release", .text = "c", .a = 'c' }));
    try app.expect("Tab::0:press Enter::0:repeat C::99:press c:c:99:release ");
    // A browser says only the name.
    try app.step(&host, try host.read(.{ .kind = "key", .text = "Q", .modifiers = Mod.shift }));
    try app.step(&host, try host.read(.{ .kind = "ime", .text = "\xe8\xaa\x9e" }));
    try app.step(&host, try host.read(.{ .kind = "paste", .text = "two\nlines" }));
    try app.expect("Q:Q:113:press :\xe8\xaa\x9e:0:press :two\nlines:0:press:pasted ");
    // The app's own keys come first.
    try app.step(&host, try host.read(.{ .kind = "key", .text = "C", .a = 'c', .modifiers = Mod.control | Mod.shift }));
    try app.expect("");
    try t.expectEqual(1, app.asked);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const state = try host.state(arena.allocator(), &host.frame.?);
    try t.expect(std.mem.indexOf(u8, state, "\"what\":\"copy\"") != null);
    try t.expect(std.mem.indexOf(u8, state, "\"caret\":{\"x\":5") != null);
    try t.expectEqualStrings("chosen", host.files.data.items);
    try t.expectEqual(0, host.files.waiting.items.len);
    // Without the flag, Tab goes on as usual.
    app.taking = false;
    try app.step(&host, .none);
    try app.step(&host, try host.read(.{ .kind = "key", .text = "Tab" }));
    try app.expect("");
    try t.expect(host.viewer.core.focus_node.? != app.id);
}

test "other buttons, text being composed, and what is asked of the host" {
    const Bench = struct {
        got: std.ArrayList(u8) = .empty,
        take: bool = true,
        menus: u32 = 0,
        id: u32 = 0,

        fn step(app: *@This(), host: *Host, event: ui_mod.Event) !void {
            try host.begin(.{ .width = 300, .height = 200 }, event);
            while (try host.next()) |ui| {
                const area = ui.add("area", .canvas, .{ .width = .{ .number = 100 }, .height = .{ .number = 50 }, .interactive = .focusable, .flags = .{ .keys = true } });
                app.id = area.id;
                if (app.take) if (ui.otherButton(area)) |b| {
                    try app.got.print(t.allocator, "{s} {} {d},{d} ", .{ @tagName(b.which), b.down, b.at[0], b.at[1] });
                    ui.openLink("https://example.org");
                    ui.notify("Title", "Text");
                };
                if (ui.menuAsked(area) != null) app.menus += 1;
                ui.windowTitle("Name");
                ui.caret(.{ .x = 0, .y = 0, .width = 1, .height = 1 });
                if (ui.composed(area).len > 0) try app.got.print(t.allocator, "({s}) ", .{ui.composed(area)});
                if (ui.keystroke(area)) |k| try app.got.print(t.allocator, "{s} ", .{k.text});
                if (!ui.active()) try app.got.print(t.allocator, "away ", .{});
            }
            _ = try host.finish();
        }
    };
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: Bench = .{};
    defer app.got.deinit(t.allocator);
    try app.step(&host, .none);
    try t.expectEqual(1, host.files.requests.items.len);
    try app.step(&host, try host.read(.{ .kind = "button", .x = 15, .y = 30, .a = 2, .b = 1 }));
    try t.expect(host.handled);
    // The title is not said again.
    try t.expectEqual(2, host.files.requests.items.len);
    try t.expectEqualStrings("https://example.orgText", host.files.data.items);
    app.take = false;
    try app.step(&host, try host.read(.{ .kind = "button", .x = 15, .y = 30, .a = 3, .b = 1 }));
    // Nobody took it, so the host asks for a menu next.
    try t.expect(!host.handled);
    try app.step(&host, try host.read(.{ .kind = "menu", .x = 15, .y = 30 }));
    try t.expectEqual(1, app.menus);
    app.take = true;
    try app.step(&host, try host.read(.{ .kind = "focus", .target = app.id }));
    app.got.clearRetainingCapacity();
    try app.step(&host, try host.read(.{ .kind = "preedit", .text = "ni", .a = 2 }));
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try t.expect(std.mem.indexOf(u8, try host.state(arena.allocator(), &host.frame.?), "\"composing\":true") != null);
    try app.step(&host, try host.read(.{ .kind = "ime", .text = "你" }));
    try app.step(&host, try host.read(.{ .kind = "inactive" }));
    try app.step(&host, try host.read(.{ .kind = "active" }));
    try t.expectEqualStrings("(ni) 你 away ", app.got.items);
}
