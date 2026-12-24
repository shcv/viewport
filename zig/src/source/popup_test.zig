//! Popups, the controls made of them, and changes that take time.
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
    try t.expectEqual(3, host.frame.?.layers.items.len);
    try t.expect(!(try find(&host, .listbox, "Kind")).?.inert);
    try app.key(&host, "Escape");
    try t.expect(app.renaming and host.frame.?.layers.items.len == 2);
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
    // The dialog's backdrop: the only black rectangle as large as the window.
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
    app.time.? += 40;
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
