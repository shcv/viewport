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
