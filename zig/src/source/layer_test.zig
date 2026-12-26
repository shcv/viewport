//! Layers, the controls made of them, and changes that take time.
const std = @import("std");
const t = std.testing;
const types = @import("../core/types.zig");
const ui_mod = @import("ui.zig");
const w = @import("widgets.zig");
const embedded = @import("../viewer/embedded.zig");
const semantics = @import("../viewer/semantics.zig");
const Ui = ui_mod.Ui;
const Host = ui_mod.Host;

const materials = [_][]const u8{ "Wood", "Brick", "Stone", "Steel", "Straw", "Glass", "Cork", "Clay", "Lime", "Slate", "Tile", "Zinc" };

const App = struct {
    material: ?usize = 0,
    command: ?usize = null,
    renaming: bool = false,
    under: u32 = 0,
    renamed: bool = false,
    tips: bool = false,
    builds: u32 = 0,
    wide: bool = false,
    time: ?f64 = null,

    fn build(app: *App, ui: *Ui) void {
        app.builds += 1;
        _ = w.row(ui, 8);
        if (w.menu(ui, "file", .{ .label = "File" }, &.{ .{ .label = "New" }, .{ .label = "Open", .disabled = true }, .{ .label = "Save", .action = "file.save" } })) |i| app.command = i;
        if (w.select(ui, "material", .{ .name = "Material", .labels = &materials, .selected = app.material })) |i| app.material = i;
        ui.end();
        const under = w.buttonNode(ui, "under", .{ .label = "Under" });
        if (ui.clicked(under)) app.under += 1;
        if (app.tips) w.tooltip(ui, under, "Lies under the menus");
        if (w.button(ui, "rename", .{ .label = "Rename" })) app.renaming = true;
        if (app.renaming) {
            const box = w.dialog(ui, "dialog", "Rename wall", 240);
            defer ui.end();
            if (w.select(ui, "inner", .{ .name = "Kind", .labels = &.{ "Inner", "Outer" }, .selected = 0 }) != null) app.renamed = true;
            if (w.button(ui, "ok", .{ .label = "OK" }) or ui.dismissed(box)) app.renaming = false;
        }
        const bar = ui.add("bar", .box, .{ .height = .{ .number = 10 }, .background = .{ .literal = "#ff0000" } });
        ui.look(bar).width = .{ .number = ui.animate("bar", if (app.wide) 100 else 0, .{ .duration = 100, .easing = .linear }) };
    }

    fn step(app: *App, host: *Host, e: ui_mod.Event) !*embedded.Frame {
        try host.begin(.{ .width = 400, .height = 300, .time = app.time }, e);
        while (try host.next()) |ui| app.build(ui);
        const f = try host.finish();
        try t.expectEqual(0, f.issues.items.len);
        return f;
    }

    fn key(app: *App, host: *Host, name: []const u8) !void {
        _ = try app.step(host, .{ .input = .{ .input = .{ .kind = .key, .key_name = name } } });
    }

    fn click(app: *App, host: *Host, x: f32, y: f32) !void {
        _ = try app.step(host, .{ .input = .{ .input = .{ .kind = .pointer_down, .x = x, .y = y, .buttons = 1 } } });
        _ = try app.step(host, .{ .input = .{ .input = .{ .kind = .pointer_up, .x = x, .y = y } } });
    }

    fn clickOn(app: *App, host: *Host, role: types.Role, name: []const u8) !void {
        const b = (try find(host, role, name)).?.bounds;
        try app.click(host, b.x + b.width / 2, b.y + b.height / 2);
    }
};

fn find(host: *Host, role: types.Role, name: []const u8) !?semantics.Item {
    return semantics.find((try host.frame.?.snapshot()).nodes, role, name);
}

fn focusName(host: *Host) ![]const u8 {
    const s = try host.frame.?.snapshot();
    for (s.nodes) |n| if (n.id == s.focus) return n.name;
    return "";
}

test "a menu opens in its own layer, and the keyboard and pointer work it" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: App = .{};
    var f = try app.step(&host, .none);
    const height = f.bounds((try find(&host, .button, "Under")).?.id).?;
    try app.clickOn(&host, .button, "File");
    f = &host.frame.?;
    try t.expectEqual(2, f.layers.items.len);
    // Nothing on the page moved.
    try t.expectEqual(height, f.bounds((try find(&host, .button, "Under")).?.id).?);
    try t.expect((try find(&host, .button, "File")).?.expanded);
    try t.expectEqualStrings("New", try focusName(&host));
    // Disabled items are passed over, both ways.
    try app.key(&host, "ArrowDown");
    try t.expectEqualStrings("Save", try focusName(&host));
    try app.key(&host, "ArrowDown");
    try t.expectEqualStrings("New", try focusName(&host));
    try app.key(&host, "s");
    try t.expectEqualStrings("Save", try focusName(&host));
    try app.key(&host, "Enter");
    try t.expectEqual(@as(?usize, 2), app.command);
    try t.expectEqual(1, host.frame.?.layers.items.len);
    try t.expectEqualStrings("File", try focusName(&host));

    // Escape closes it and gives the focus back.
    try app.key(&host, "Enter");
    try t.expectEqual(2, host.frame.?.layers.items.len);
    try app.key(&host, "Escape");
    try t.expectEqual(1, host.frame.?.layers.items.len);
    try t.expectEqualStrings("File", try focusName(&host));

    // Pressing its button again closes it, instead of closing and opening.
    try app.clickOn(&host, .button, "File");
    try app.clickOn(&host, .button, "File");
    try t.expectEqual(1, host.frame.?.layers.items.len);

    // The menu covers the button below it: a click on its edge goes nowhere.
    try app.clickOn(&host, .button, "File");
    const box = (try find(&host, .menu, "File")).?.bounds;
    try app.click(&host, box.x + 2, box.y + 2);
    try t.expectEqual(0, app.under);
    try t.expectEqual(2, host.frame.?.layers.items.len);
    // Elsewhere it closes the menu and does what it says.
    const under = (try find(&host, .button, "Under")).?.bounds;
    try app.click(&host, under.x + under.width - 5, under.y + 5);
    try t.expectEqual(1, app.under);
    try t.expectEqual(1, host.frame.?.layers.items.len);

    // Tab leaves, and that closes it too.
    try app.clickOn(&host, .button, "File");
    try app.key(&host, "Tab");
    try t.expectEqual(1, host.frame.?.layers.items.len);
    try t.expectEqualStrings("Material", try focusName(&host));
    // By name, for agents.
    try app.clickOn(&host, .button, "File");
    app.command = null;
    _ = try app.step(&host, .{ .action = "file.save" });
    try t.expectEqual(@as(?usize, 2), app.command);
}

test "menus in menus, by keyboard, by pointer and by name" {
    const Nested = struct {
        chosen: ?usize = null,
        time: ?f64 = 1000,
        width: f32 = 700,

        const items = [_]w.Item{
            .{ .label = "New", .shortcut = "mod+n" },
            .{ .label = "Export", .apart = true, .items = &.{
                .{ .label = "Picture", .items = &.{ .{ .label = "PNG", .action = "export.png", .shortcut = "mod+e" }, .{ .label = "SVG" } } },
                .{ .label = "Text" },
            } },
            .{ .label = "Import", .disabled = true, .items = &.{.{ .label = "Hidden", .shortcut = "mod+i" }} },
            .{ .label = "Close" },
        };

        fn step(app: *@This(), host: *Host, e: ui_mod.Event) !void {
            try host.begin(.{ .width = app.width, .height = 400, .time = app.time }, e);
            while (try host.next()) |ui| {
                _ = w.row(ui, 0);
                if (w.menu(ui, "file", .{ .label = "File" }, &items)) |i| app.chosen = i;
                ui.end();
            }
            _ = try host.finish();
        }
        fn key(app: *@This(), host: *Host, name: []const u8, modifiers: u32) !void {
            try app.step(host, .{ .input = .{ .input = .{ .kind = .key, .key_name = name, .modifiers = modifiers } } });
        }
        fn over(app: *@This(), host: *Host, name: []const u8) !void {
            const b = (try find(host, .menuitem, name)).?.bounds;
            try app.step(host, .{ .input = .{ .input = .{ .kind = .pointer_move, .x = b.x + 20, .y = b.y + 10 } } });
        }
        fn rest(app: *@This(), host: *Host, ms: f64) !void {
            app.time.? += ms;
            try app.step(host, .frame);
        }
        fn click(app: *@This(), host: *Host, role: types.Role, name: []const u8) !void {
            const b = (try find(host, role, name)).?.bounds;
            for ([_]types.InputKind{ .pointer_down, .pointer_up }) |kind| {
                try app.step(host, .{ .input = .{ .input = .{ .kind = kind, .x = b.x + 20, .y = b.y + 10, .buttons = if (kind == .pointer_down) 1 else 0 } } });
            }
            app.time.? += 1000; // Until it is where it should be.
            try app.step(host, .frame);
        }
        fn layers(host: *const Host) usize {
            return host.frame.?.layers.items.len;
        }
    };
    const beside = struct {
        /// Where what is in Export opens, in a window this wide.
        fn beside(app: *Nested, host: *Host, width: f32) !types.ComputedLayout {
            app.width = width;
            try app.step(host, .none);
            if (Nested.layers(host) > 1) for (0..2) |_| try app.key(host, "Escape", 0);
            try app.click(host, .button, "File");
            try app.key(host, "ArrowDown", 0);
            try app.key(host, "ArrowRight", 0);
            return (try find(host, .menuitem, "Text")).?.bounds;
        }
    }.beside;
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: Nested = .{};
    try app.step(&host, .none);
    try app.click(&host, .button, "File");
    // The line takes space between the first two.
    const first = (try find(&host, .menuitem, "New")).?.bounds;
    try t.expectEqual(first.y + first.height + 9, (try find(&host, .menuitem, "Export")).?.bounds.y);
    try app.key(&host, "ArrowDown", 0);
    try app.key(&host, "ArrowRight", 0);
    try t.expectEqualStrings("Picture", try focusName(&host));
    try t.expectEqual(3, Nested.layers(&host));
    // Only the menu with the focus moves.
    try app.key(&host, "ArrowDown", 0);
    try t.expectEqualStrings("Text", try focusName(&host));
    try app.key(&host, "p", 0);
    try app.key(&host, "Enter", 0);
    try t.expectEqualStrings("PNG", try focusName(&host));
    try t.expectEqual(4, Nested.layers(&host));
    try app.key(&host, "ArrowLeft", 0);
    try t.expectEqualStrings("Picture", try focusName(&host));
    try app.key(&host, "ArrowRight", 0);
    try app.key(&host, "End", 0);
    try app.key(&host, "Enter", 0);
    try t.expectEqualStrings("SVG", w.itemAt(&Nested.items, app.chosen.?).?.label);
    try t.expectEqual(1, Nested.layers(&host));
    try t.expectEqualStrings("File", try focusName(&host));

    // By pointer, after it rests. The way into the open menu may cross others.
    try app.click(&host, .button, "File");
    try app.over(&host, "Export");
    try t.expectEqual(2, Nested.layers(&host));
    try app.rest(&host, 250);
    try t.expectEqual(3, Nested.layers(&host));
    try t.expectEqualStrings("New", try focusName(&host));
    try app.rest(&host, 1000);
    try app.over(&host, "Close");
    try app.rest(&host, 50);
    try app.over(&host, "Text");
    try app.rest(&host, 1000);
    try t.expectEqual(3, Nested.layers(&host));
    try app.over(&host, "Close");
    try app.rest(&host, 250);
    try t.expectEqual(2, Nested.layers(&host));
    try app.over(&host, "Import");
    try app.rest(&host, 1000);
    try t.expectEqual(2, Nested.layers(&host));
    try app.over(&host, "Export");
    try app.rest(&host, 250);
    try app.rest(&host, 1000);
    try app.click(&host, .menuitem, "Text");
    try t.expectEqualStrings("Text", w.itemAt(&Nested.items, app.chosen.?).?.label);
    try t.expectEqual(1, Nested.layers(&host));

    // Beside it if there is room.
    const right = try beside(&app, &host, 700);
    try t.expect(right.x >= (try find(&host, .menuitem, "Export")).?.bounds.x + 100);
    // Else in its place, with a way back on top.
    const inside = try beside(&app, &host, 240);
    try t.expectEqual(2, Nested.layers(&host));
    try t.expectEqualStrings("Picture", try focusName(&host));
    try t.expectEqual(null, try find(&host, .menuitem, "Close"));
    try t.expect(inside.x >= 0 and inside.x + inside.width <= 240);
    try t.expectEqualStrings("Back", (try find(&host, .menuitem, "Export")).?.description.?);
    try app.key(&host, "Enter", 0);
    try t.expectEqualStrings("PNG", try focusName(&host));
    try app.key(&host, "ArrowLeft", 0);
    try t.expectEqualStrings("Picture", try focusName(&host));
    try app.click(&host, .menuitem, "Picture");
    app.chosen = null;
    try app.click(&host, .menuitem, "SVG");
    try t.expectEqualStrings("SVG", w.itemAt(&Nested.items, app.chosen.?).?.label);
    try t.expectEqual(1, Nested.layers(&host));
    _ = try beside(&app, &host, 240);
    try app.click(&host, .menuitem, "Export");
    try t.expectEqualStrings("Export", try focusName(&host));
    try t.expect(try find(&host, .menuitem, "Close") != null);
    _ = try app.key(&host, "Enter", 0);
    try app.key(&host, "Escape", 0);
    try t.expectEqualStrings("Export", try focusName(&host));
    try app.key(&host, "Escape", 0);
    try t.expectEqual(1, Nested.layers(&host));

    // Closed, by key and by name. What is in a disabled item is off too.
    app.chosen = null;
    try app.key(&host, "i", types.Modifiers.control);
    try t.expectEqual(null, app.chosen);
    try app.key(&host, "e", types.Modifiers.control);
    try t.expectEqualStrings("PNG", w.itemAt(&Nested.items, app.chosen.?).?.label);
    app.chosen = null;
    try app.step(&host, .{ .action = "export.png" });
    try t.expectEqualStrings("PNG", w.itemAt(&Nested.items, app.chosen.?).?.label);
    try t.expectEqual(null, w.itemAt(&Nested.items, 10));
}

test "a long list fits the window and follows the keyboard and wheel" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: App = .{ .material = 8 };
    _ = try app.step(&host, .none);
    try t.expectEqualStrings("Lime", (try find(&host, .combobox, "Material")).?.value.?);
    try app.clickOn(&host, .combobox, "Material");
    const box = (try find(&host, .listbox, "Material")).?.bounds;
    try t.expect(box.y + box.height <= 300 and box.height > 100);
    try t.expect(box.width >= (try find(&host, .combobox, "Material")).?.bounds.width);
    try t.expectEqualStrings("Lime", try focusName(&host));
    const in = struct {
        fn view(h: *Host, outer: types.ComputedLayout, name: []const u8) !bool {
            const b = (try find(h, .option, name)).?.bounds;
            return b.y >= outer.y and b.y + b.height <= outer.y + outer.height;
        }
    }.view;
    try t.expect(try in(&host, box, "Lime") and !try in(&host, box, "Wood"));
    try app.key(&host, "End");
    try t.expect(try in(&host, box, "Zinc"));
    try app.key(&host, "ArrowDown");
    try t.expect(try in(&host, box, "Wood") and !try in(&host, box, "Zinc"));
    _ = try app.step(&host, .{ .input = .{ .input = .{ .kind = .pointer_move, .x = box.x + 20, .y = box.y + 20 } } });
    _ = try app.step(&host, .{ .scroll = .{ 0, 500 } });
    try t.expect(try in(&host, box, "Zinc"));
    try app.clickOn(&host, .option, "Zinc");
    try t.expectEqual(@as(?usize, 11), app.material);
    try t.expectEqualStrings("Material", try focusName(&host));
}

test "a dialog keeps input to itself and what opens from it" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: App = .{};
    _ = try app.step(&host, .none);
    try app.clickOn(&host, .button, "Rename");
    const box = (try find(&host, .dialog, "Rename wall")).?;
    try t.expectEqual(@as(?u32, box.id), host.frame.?.scope);
    try t.expectEqual(@as(f32, 80), box.bounds.x);
    try t.expectEqualStrings("Kind", try focusName(&host));
    const state = try host.frame.?.snapshot();
    try t.expect(state.nodes[0].inert and !box.inert);
    for ([_][]const u8{ "OK", "Kind", "OK" }) |name| {
        try app.key(&host, "Tab");
        try t.expectEqualStrings(name, try focusName(&host));
    }
    // A press on its background keeps the focus.
    try app.click(&host, box.bounds.x + 3, box.bounds.y + 3);
    try t.expectEqualStrings("OK", try focusName(&host));
    // A list opened from it works, and Escape closes only that.
    try app.clickOn(&host, .combobox, "Kind");
    try t.expectEqual(4, host.frame.?.layers.items.len);
    try t.expect(!(try find(&host, .listbox, "Kind")).?.inert);
    try app.key(&host, "Escape");
    try t.expect(app.renaming and host.frame.?.layers.items.len == 3);
    try app.clickOn(&host, .combobox, "Kind");
    try app.clickOn(&host, .option, "Outer");
    try t.expect(app.renamed and app.renaming);
    try t.expectEqualStrings("Kind", try focusName(&host));
    // A press outside closes it, and does nothing else.
    const under = (try find(&host, .button, "Under")).?.bounds;
    try app.click(&host, under.x + 5, under.y + 5);
    try t.expect(!app.renaming);
    try t.expectEqual(0, app.under);
    try t.expectEqualStrings("Rename", try focusName(&host));
    try app.clickOn(&host, .button, "Rename");
    try app.key(&host, "Escape");
    try t.expect(!app.renaming);
}

fn alpha(list: embedded.DrawList) f32 {
    // The dialog's cover: the only black rectangle as large as the window.
    for (list.rects[0..list.rect_count]) |r| if (r.rect[2] == 400 and r.rect[3] == 300 and r.color[0] == 0) return r.color[3];
    return 0;
}

test "a dialog fades in and out, and can turn back half way" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: App = .{ .time = 1000 };
    _ = try (try app.step(&host, .none)).drawList(1);
    try t.expectEqual(@as(?f64, null), host.wait());
    const at_rest = (try host.frame.?.drawList(1)).rect_count;
    app.renaming = true;
    var last = alpha(try (try app.step(&host, .none)).drawList(1));
    try t.expectEqual(0, last);
    const builds = app.builds;
    for (0..3) |_| {
        try t.expectEqual(@as(?f64, 0), host.wait());
        app.time.? += 30;
        const now = alpha(try (try app.step(&host, .frame)).drawList(1));
        try t.expect(now > last and now < 0.4);
        last = now;
    }
    // The app was not asked again.
    try t.expectEqual(builds, app.builds);
    app.time.? += 160;
    try t.expectApproxEqAbs(@as(f32, 0.4), alpha(try (try app.step(&host, .frame)).drawList(1)), 0.001);
    try t.expectEqual(@as(?f64, null), host.wait());

    app.renaming = false;
    _ = try (try app.step(&host, .none)).drawList(1);
    app.time.? += 20;
    const f = try app.step(&host, .frame);
    last = alpha(try f.drawList(1));
    try t.expect(last > 0 and last < 0.4);
    // It is only a picture now.
    try t.expectEqual(1, f.layers.items.len);
    try t.expect((try find(&host, .dialog, "Rename wall")) == null);
    // Opened again, it goes on from there.
    app.renaming = true;
    try t.expectApproxEqAbs(last, alpha(try (try app.step(&host, .none)).drawList(1)), 0.001);
    app.renaming = false;
    _ = try (try app.step(&host, .none)).drawList(1);
    app.time.? += 500;
    const list = try (try app.step(&host, .frame)).drawList(1);
    try t.expectEqual(at_rest, list.rect_count);
    try t.expectEqual(@as(?f64, null), host.wait());
}

test "a frame that only animates uses the text engine it is given" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    const stack: *const @import("../viewer/text_stack.zig").TextStack = &@import("../viewer/text_stack.zig").canonical();
    for ([_]ui_mod.Event{ .none, .frame }) |event| {
        try host.begin(.{ .width = 100, .height = 100, .stack = stack, .time = 1 }, event);
        while (try host.next()) |ui| _ = w.text(ui, "Text");
        const f = try host.finish();
        try t.expectEqual(stack, f.stack.?);
        // An app may drop an engine that lives only as long as the event.
        f.stack = null;
    }
    try t.expect(host.replayed);
}

test "colors fade, sizes grow step by step, and less motion means no movement" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: App = .{ .time = 0 };
    _ = try (try app.step(&host, .none)).drawList(1);
    const under = (try find(&host, .button, "Under")).?;
    const fill = struct {
        fn of(list: embedded.DrawList, b: types.ComputedLayout) [4]f32 {
            for (list.rects[0..list.rect_count]) |r| if (r.rect[1] == b.y and r.rect[2] == b.width and r.rect[3] == b.height) return r.color;
            unreachable;
        }
    }.of;
    const plain = fill(try host.frame.?.drawList(1), under.bounds);
    _ = try app.step(&host, .{ .input = .{ .input = .{ .kind = .pointer_move, .x = under.bounds.x + 5, .y = under.bounds.y + 5 } } });
    try t.expectEqual(plain, fill(try host.frame.?.drawList(1), under.bounds));
    app.time = 40;
    const half = fill(try (try app.step(&host, .frame)).drawList(1), under.bounds);
    app.time = 100;
    const full = fill(try (try app.step(&host, .frame)).drawList(1), under.bounds);
    try t.expect(!std.meta.eql(plain, half) and !std.meta.eql(half, full) and !std.meta.eql(plain, full));

    // A change of layout builds again for every step.
    app.wide = true;
    _ = try app.step(&host, .none);
    for ([_]f64{ 150, 175, 200 }, [_]f32{ 50, 75, 100 }) |time, width| {
        try t.expectEqual(@as(?f64, 0), host.wait());
        app.time = time;
        const f = try app.step(&host, .frame);
        const wide = for (f.tree.root.?.children.items) |n| {
            if (n.look.height != null and n.look.height.?.number == 10) break n.computed_layout.?.width;
        } else 0;
        try t.expectApproxEqAbs(width, wide, 0.01);
    }
    _ = try host.frame.?.drawList(1);
    try t.expectEqual(@as(?f64, null), host.wait());

    // The dialog appears in its place, without growing.
    host.view.still = true;
    app.renaming = true;
    try host.begin(.{ .width = 400, .height = 300, .time = 300, .still = true }, .none);
    while (try host.next()) |ui| app.build(ui);
    _ = try (try host.finish()).drawList(1);
    try host.begin(.{ .width = 400, .height = 300, .time = 330, .still = true }, .frame);
    const list = try (try host.finish()).drawList(1);
    const box = (try find(&host, .dialog, "Rename wall")).?.bounds;
    const shown = for (list.rects[0..list.rect_count]) |r| {
        if (r.rect[0] == box.x and r.rect[2] == box.width) break r.color[3];
    } else 0;
    try t.expect(shown > 0 and shown < 1);
}

test "a tooltip waits, takes no input and describes its element" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: App = .{ .time = 0, .tips = true };
    _ = try app.step(&host, .none);
    const under = (try find(&host, .button, "Under")).?;
    try t.expectEqualStrings("Lies under the menus", under.description.?);
    const over: ui_mod.Event = .{ .input = .{ .input = .{ .kind = .pointer_move, .x = under.bounds.x + 5, .y = under.bounds.y + 5 } } };
    var f = try app.step(&host, over);
    try t.expectEqual(1, f.layers.items.len);
    try t.expectEqual(@as(?f64, 500), host.wait());
    app.time = 200;
    f = try app.step(&host, over);
    _ = try f.drawList(1);
    try t.expectEqual(@as(?f64, 300), host.wait());
    app.time = 500;
    f = try app.step(&host, .frame);
    try t.expectEqual(2, f.layers.items.len);
    const tip = (try find(&host, .tooltip, "Lies under the menus")).?;
    try t.expect(tip.bounds.y + tip.bounds.height <= under.bounds.y or tip.bounds.y >= under.bounds.y + under.bounds.height);
    // What is under it still gets the pointer.
    try t.expect(f.router(0).hit(tip.bounds.x + 5, tip.bounds.y + 5) == null or f.router(0).hit(tip.bounds.x + 5, tip.bounds.y + 5).?.id != tip.id);
    f = try app.step(&host, .{ .input = .{ .input = .{ .kind = .pointer_move, .x = 390, .y = 290 } } });
    try t.expectEqual(1, f.layers.items.len);
}

const Board = struct {
    open: bool = true,
    menu: bool = false,
    undone: u32 = 0,
    page: u32 = 0,
    lifted: ?usize = null,
    rows: [3]u32 = @splat(0),
    dot: u32 = 0,

    fn build(b: *Board, ui: *Ui) void {
        // First on the page, but over the dialog.
        const note = ui.begin("note", .box, .{ .layer = 40, .place = .{ .side = .over, .@"align" = .end, .align_y = .end, .gap = 16, .anchor = types.Place.WINDOW } });
        if (w.button(ui, "undo", .{ .label = "Undo" })) b.undone += 1;
        _ = note;
        ui.end();
        if (w.button(ui, "page", .{ .label = "Page" })) b.page += 1;
        const list = ui.begin("list", .scroll, .{ .height = .{ .number = 70 }, .gap = 10 });
        list.props.role = .list;
        for (0..3) |i| {
            const row = ui.begin(i, .box, .{ .height = .{ .number = 30 }, .interactive = .clickable, .role = .listitem });
            defer ui.end();
            row.props.name = ([_][]const u8{ "One", "Two", "Three" })[i];
            b.rows[i] = row.id;
            if (b.lifted == i) {
                ui.extra(row).layer = 10;
                ui.look(row).pose = .{ .y = 25 };
            }
            const dot = ui.add("dot", .box, .{ .width = .{ .number = 10 }, .height = .{ .number = 10 }, .place = .{ .side = .over, .@"align" = .end, .gap = -4 }, .background = .{ .literal = "#00ff00" } });
            if (i == 0) b.dot = dot.id;
        }
        ui.end();
        if (!b.open) return;
        const box = w.dialog(ui, "box", "Box", 200);
        defer ui.end();
        if (w.menu(ui, "more", .{ .label = "More" }, &.{.{ .label = "Item" }}) != null) b.menu = true;
        if (ui.dismissed(box)) b.open = false;
    }

    fn step(b: *Board, host: *Host, event: ui_mod.Event) !*embedded.Frame {
        try host.begin(.{ .width = 400, .height = 300 }, event);
        while (try host.next()) |ui| b.build(ui);
        return host.finish();
    }

    fn click(b: *Board, host: *Host, id: u32) !void {
        const r = host.frame.?.bounds(id).?;
        for ([_]types.InputKind{ .pointer_down, .pointer_up }) |kind| {
            _ = try b.step(host, .{ .input = .{ .input = .{ .kind = kind, .x = r.x + r.width / 2, .y = r.y + r.height / 2, .buttons = if (kind == .pointer_down) 1 else 0 } } });
        }
    }
};

test "layers stack by number within the one they are declared in" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var b: Board = .{};
    var f = try b.step(&host, .none);
    const more = (try find(&host, .button, "More")).?;
    try b.click(&host, more.id);
    f = &host.frame.?;
    // The page, the dialog's cover, the dialog, its menu, and the note.
    try t.expectEqual(5, f.layers.items.len);
    try t.expectEqualSlices(u8, &.{ 0, 30, 30, 20, 40 }, &.{ f.layers.items[0].root.layer(), f.layers.items[1].root.layer(), f.layers.items[2].root.layer(), f.layers.items[3].root.layer(), f.layers.items[4].root.layer() });
    try t.expectEqual(2, f.layers.items[3].base);
    try t.expectEqual(0, f.layers.items[4].base);
    // The note is over the dialog, so it still works. The page does not.
    const undo = (try find(&host, .button, "Undo")).?;
    try t.expectEqual(@as(f32, 384), undo.bounds.x + undo.bounds.width);
    try t.expectEqual(@as(f32, 284), undo.bounds.y + undo.bounds.height);
    try b.click(&host, (try find(&host, .button, "More")).?.id);
    b.open = true;
    _ = try b.step(&host, .none);
    try t.expect(!(try find(&host, .button, "Undo")).?.inert);
    // Escape goes to the dialog, although the note is higher.
    _ = try b.step(&host, .{ .input = .{ .input = .{ .kind = .key, .key_name = "Escape" } } });
    try t.expect(!b.open);
    b.open = true;
    _ = try b.step(&host, .none);
    try b.click(&host, undo.id);
    try t.expectEqual(1, b.undone);
    b.open = true;
    _ = try b.step(&host, .none);
    try b.click(&host, (try find(&host, .button, "Page")).?.id);
    try t.expectEqual(0, b.page);
}

test "a lifted row keeps its space, and a badge its corner" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var b: Board = .{ .open = false };
    var f = try b.step(&host, .none);
    const rest = [_]types.ComputedLayout{ f.bounds(b.rows[0]).?, f.bounds(b.rows[1]).?, f.bounds(b.rows[2]).? };
    const dot = f.bounds(b.dot).?;
    try t.expectEqual(rest[0].x + rest[0].width + 4, dot.x + dot.width);
    try t.expectEqual(rest[0].y - 4, dot.y);
    // Each is drawn once, and cut off by the list: the last row is out of view.
    const count = struct {
        fn count(list: embedded.DrawList) usize {
            var n: usize = 0;
            for (list.rects[0..list.rect_count]) |r| if (r.rect[2] == 10 and r.rect[3] == 10 and r.color[1] == 1) {
                n += 1;
            };
            return n;
        }
    }.count;
    try t.expectEqual(2, count(try f.drawList(1)));

    b.lifted = 1;
    f = try b.step(&host, .none);
    try t.expectEqual(3, f.layers.items.len);
    try t.expectEqual(b.rows[1], f.layers.items[1].root.id);
    for (rest, b.rows) |want, id| try t.expectEqual(want, f.bounds(id).?);
    try t.expectEqual(2, count(try f.drawList(1)));
    // It keeps its turn too.
    for ([_][]const u8{ "Page", "One", "Two", "Three", "Undo" }) |name| {
        _ = try b.step(&host, .{ .input = .{ .input = .{ .kind = .key, .key_name = "Tab" } } });
        try t.expectEqualStrings(name, try focusName(&host));
    }
}

test "a size rule can name an element in another layer" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    try host.begin(.{ .width = 400, .height = 300 }, .none);
    var ids: [2]u32 = undefined;
    while (try host.next()) |ui| {
        const wide = ui.begin("wide", .box, .{ .width = .{ .number = 170 }, .height = .{ .number = 20 } });
        const sheet = ui.add("sheet", .box, .{ .layer = 1, .place = .{ .@"align" = .end, .gap = 3 }, .height = .{ .number = 40 } });
        ui.extra(sheet).rules = &.{.{ .source = .{ .width_of = wide.id }, .scale = 0.5 }};
        ids = .{ wide.id, sheet.id };
        ui.end();
    }
    const f = try host.finish();
    try t.expectEqual(0, f.issues.items.len);
    const wide = f.bounds(ids[0]).?;
    try t.expectEqual(types.ComputedLayout{ .x = wide.x + 85, .y = wide.y + 23, .width = 85, .height = 40 }, f.bounds(ids[1]).?);
}

const Tiles = struct {
    /// The keys in the list, in order.
    order: []const u8 = &.{ 1, 2, 3 },
    first: u32 = 0,
    time: f64 = 0,
    width: f32 = 400,
    still: bool = false,
    lifted: bool = false,
    scroll: f32 = 0,
    easing: types.Transition.Easing = .linear,

    /// Where tile 3 is drawn, from the top of the list, or null if it is not.
    fn step(tiles: *Tiles, host: *Host, event: ui_mod.Event) !?f32 {
        try host.begin(.{ .width = tiles.width, .height = 300, .time = tiles.time, .still = tiles.still }, event);
        while (try host.next()) |ui| {
            const list = ui.begin("list", .scroll, .{ .height = .{ .number = 200 } });
            defer ui.end();
            list.props.scroll_top = tiles.scroll;
            // Its box has no key, so another ID in each frame.
            _ = ui.begin(null, .box, .{});
            defer ui.end();
            for (tiles.order) |key| {
                const tile = ui.add(key, .box, .{ .height = .{ .number = 40 }, .exit = .{ .opacity = 0 } });
                ui.look(tile).transition = .{ .duration = 100, .easing = tiles.easing, .glide = true };
                if (key != 3) continue;
                ui.look(tile).background = .{ .literal = "#ff0000" };
                if (tiles.lifted) {
                    ui.extra(tile).layer = 10;
                    ui.look(tile).pose = .{ .y = 25 };
                }
            }
        }
        const list = try (try host.finish()).drawList(1);
        for (list.rects[0..list.rect_count]) |r| if (r.color[0] == 1 and r.color[1] == 0) return r.rect[1];
        return null;
    }
};

test "elements glide to a new place, but not because of a scroll or a new window" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var tiles: Tiles = .{};
    try t.expectEqual(80, try tiles.step(&host, .none));
    tiles.order = &.{ 1, 3 };
    try t.expectEqual(80, try tiles.step(&host, .none));
    try t.expectEqual(@as(?f64, 0), host.wait());
    tiles.time = 50;
    try t.expectEqual(60, try tiles.step(&host, .frame));
    // Turned back half way.
    tiles.order = &.{ 1, 2, 3 };
    try t.expectEqual(60, try tiles.step(&host, .none));
    tiles.time = 100;
    try t.expectEqual(70, try tiles.step(&host, .frame));
    tiles.time = 150;
    try t.expectEqual(80, try tiles.step(&host, .frame));
    try t.expectEqual(@as(?f64, null), host.wait());
    tiles.scroll = 15;
    try t.expectEqual(65, try tiles.step(&host, .none));
    tiles.width = 300;
    tiles.order = &.{ 3, 1, 2 };
    try t.expectEqual(-15, try tiles.step(&host, .none));
    tiles.still = true;
    tiles.order = &.{ 1, 2, 3 };
    try t.expectEqual(65, try tiles.step(&host, .none));
    // Dragged a little further, then let go in another place.
    tiles.still = false;
    tiles.scroll = 0;
    _ = try tiles.step(&host, .none);
    tiles.lifted = true;
    _ = try tiles.step(&host, .none);
    tiles.time += 100;
    try t.expectEqual(105, try tiles.step(&host, .frame));
    tiles.lifted = false;
    tiles.order = &.{ 3, 1, 2 };
    try t.expectEqual(105, try tiles.step(&host, .none));
    tiles.time += 100;
    try t.expectEqual(0, try tiles.step(&host, .frame));
    try t.expectEqual(@as(?f64, null), host.wait());
}

test "a spring keeps its speed when it turns" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var tiles: Tiles = .{ .easing = .spring, .order = &.{ 1, 2, 4, 5, 3 } };
    var last = (try tiles.step(&host, .none)).?;
    try t.expectEqual(160, last);
    tiles.order = &.{ 3, 1, 2, 4, 5 };
    _ = try tiles.step(&host, .none);
    while (tiles.time < 20) {
        tiles.time += 5;
        last = (try tiles.step(&host, .frame)).?;
    }
    tiles.order = &.{ 1, 2, 4, 5, 3 };
    try t.expectEqual(last, try tiles.step(&host, .none));
    // It goes on up for a moment, then comes back.
    tiles.time += 3;
    try t.expect((try tiles.step(&host, .frame)).? < last);
    tiles.time += 97;
    try t.expectEqual(160, try tiles.step(&host, .frame));
    try t.expectEqual(@as(?f64, null), host.wait());

    // The numbers agree with small steps of the real equation.
    const how: types.Transition = .{ .duration = 200, .easing = .spring };
    const k = 9.2 / 200.0;
    var x: f64 = 30;
    var v: f64 = -0.4;
    for (0..8000) |_| {
        v += (-k * k * x - 2 * k * v) * 0.01;
        x += v * 0.01;
    }
    const s = how.step(80);
    try t.expectApproxEqAbs(x, 30 * s.away - 0.4 * s.drift, 0.01);
    try t.expectApproxEqAbs(v, 30 * s.pull - 0.4 * s.keep, 0.001);
}

test "what opens grows from what was pressed" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: App = .{ .time = 0 };
    _ = try (try app.step(&host, .none)).drawList(1);
    try app.clickOn(&host, .button, "Rename");
    const button = (try find(&host, .button, "Rename")).?;
    const sheet = (try find(&host, .dialog, "Rename wall")).?.bounds;
    _ = try host.frame.?.drawList(1);
    app.time = 40;
    const list = try (try app.step(&host, .frame)).drawList(1);
    // The widest box that is smaller than the dialog, after its shadow.
    var r: [4]f32 = @splat(0);
    for (list.rects[0..list.rect_count]) |item| if (item.rect[2] >= r[2] and item.rect[2] < sheet.width) {
        r = item.rect;
    };
    const scale = r[2] / sheet.width;
    try t.expect(scale > 0.8 and scale < 1);
    const x = button.bounds.x + button.bounds.width / 2;
    const y = button.bounds.y + button.bounds.height / 2;
    try t.expectApproxEqAbs(x + (sheet.x - x) * scale, r[0], 0.01);
    try t.expectApproxEqAbs(y + (sheet.y - y) * scale, r[1], 0.01);

    // An item of a menu is gone by the time its dialog opens.
    var menus = try Host.init(t.allocator);
    defer menus.deinit();
    var b: Board = .{};
    _ = try b.step(&menus, .none);
    const more = (try find(&menus, .button, "More")).?.id;
    try b.click(&menus, more);
    try b.click(&menus, (try find(&menus, .menuitem, "Item")).?.id);
    try t.expect(b.menu);
    try t.expectEqual(more, menus.opener.?);
}
