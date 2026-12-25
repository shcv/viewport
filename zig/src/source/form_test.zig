const std = @import("std");
const t = std.testing;
const types = @import("../core/types.zig");
const semantics = @import("../viewer/semantics.zig");
const ui_mod = @import("ui.zig");
const w = @import("widgets.zig");
const forms = @import("forms.zig");
const Host = ui_mod.Host;
const Ui = ui_mod.Ui;

const App = struct {
    spacing: f64 = 12,
    angle: f64 = 45,
    length: f64 = 60,
    kind: usize = 0,
    color: [4]u8 = .{ 255, 0, 0, 255 },
    applied: u32 = 0,
    cancelled: bool = false,
    problem: []const u8 = "",
    width: f32 = 500,
    height: f32 = 400,

    fn build(app: *App, ui: *Ui) void {
        ui.look(ui.parent().?).height = .{ .number = app.height };
        var form = forms.begin(ui, "hatch");
        form.tabs("Pages", &.{ "Pattern", "Position" });
        if (form.page(0)) {
            form.row("Kind", .{});
            if (w.radio(ui, "kind", .{ .name = "Kind", .labels = &.{ "Lines", "Bricks", "None" }, .selected = app.kind })) |i| app.kind = i;
            form.endRow();
            form.row("Spacing", .{ .hint = "Between lines", .disabled = app.kind == 2 });
            if (w.number(ui, "spacing", .{ .name = "", .value = app.spacing, .min = 1, .max = 48, .format = .feet_inches, .disabled = app.kind == 2 })) |v| app.spacing = v;
            form.endRow();
            form.row("Angle", .{});
            if (w.number(ui, "angle", .{ .name = "", .value = app.angle, .min = 0, .max = 90, .format = comptime .unit("°", 0) })) |v| app.angle = v;
            form.endRow();
            form.row("Color", .{});
            if (forms.color(ui, "color", .{ .name = "Color", .value = app.color })) |v| app.color = v;
            form.endRow();
            form.endPage();
        }
        if (form.page(1)) {
            form.row("Length along the wall", .{});
            if (w.number(ui, "length", .{ .name = "", .value = app.length, .min = 0, .format = .feet_inches })) |v| app.length = v;
            if (app.length > 120) form.flaw("Longer than the wall");
            form.endRow();
            form.endPage();
        }
        form.notice(app.problem);
        switch (form.done(.{ .cancel = "Cancel" })) {
            .ok => app.applied += 1,
            .cancel => app.cancelled = true,
            .none, .other => {},
        }
    }

    fn step(app: *App, host: *Host, event: ui_mod.Event) !void {
        try host.begin(.{ .width = app.width, .height = app.height }, event);
        while (try host.next()) |ui| app.build(ui);
        _ = try host.finish();
    }

    fn click(app: *App, host: *Host, role: types.Role, name: []const u8) !void {
        const n = (try find(host, role, name)) orelse {
            std.debug.print("no {s}\n", .{name});
            return error.NotFound;
        };
        try app.step(host, .{ .input = .{ .input = .{ .kind = .click, .x = n.bounds.x + n.bounds.width / 2, .y = n.bounds.y + n.bounds.height / 2 } } });
    }

    fn write(app: *App, host: *Host, name: []const u8, text: []const u8) !void {
        const n = (try find(host, .textbox, name)) orelse return error.NotFound;
        try app.step(host, .{ .input = .{ .input = .{ .kind = .focus, .target = n.id } } });
        try app.step(host, .{ .input = .{ .replace = .{ .value = text, .selection = .{ .anchor = 0, .caret = if (n.value) |v| v.len else 0 } } } });
    }

    fn key(app: *App, host: *Host, name: []const u8) !void {
        try app.step(host, .{ .input = .{ .input = .{ .kind = .key, .key_name = name } } });
    }
};

fn find(host: *Host, role: types.Role, name: []const u8) !@TypeOf(semantics.find(&.{}, .button, "")) {
    return semantics.find((try host.frame.?.snapshot()).nodes, role, name);
}

fn shows(host: *Host, content: []const u8) bool {
    return has(host.frame.?.tree.root.?, content);
}

fn has(node: *const types.RenderNode, content: []const u8) bool {
    if (std.mem.eql(u8, node.props.content orelse "", content)) return true;
    for (node.children.items) |child| if (has(child, content)) return true;
    return false;
}

test "a form checks every page, and opens the one with the first problem" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: App = .{};
    try app.step(&host, .none);
    // Labels share a column, name their control and give it the focus.
    const spacing = (try find(&host, .textbox, "Spacing")).?;
    const angle = (try find(&host, .textbox, "Angle")).?;
    try t.expectEqual(spacing.bounds.x, angle.bounds.x);
    try t.expectEqualStrings("Between lines", spacing.description.?);
    try t.expectEqualStrings("1'", spacing.value.?);
    try t.expectEqualStrings("45°", angle.value.?);
    try app.step(&host, .{ .input = .{ .input = .{ .kind = .click, .x = 6, .y = angle.bounds.y + 10 } } });
    try t.expectEqual(angle.id, host.viewer.core.focus_node.?);

    // Unfinished text shows no problem until the user goes on. It is kept in
    // a page that is not shown, and OK leads back to it.
    try app.write(&host, "Angle", "4x");
    try t.expect(!shows(&host, "This is not a number"));
    try app.click(&host, .tab, "Position");
    try t.expect((try find(&host, .textbox, "Angle")) == null);
    try app.click(&host, .button, "OK");
    try t.expectEqual(0, app.applied);
    const again = (try find(&host, .textbox, "Angle")).?;
    try t.expectEqualStrings("4x", again.value.?);
    try t.expectEqualStrings("This is not a number", again.description.?);
    try t.expect(again.invalid);
    try t.expectEqual(again.id, host.viewer.core.focus_node.?);
    try t.expect(shows(&host, "This is not a number"));
    // It goes away as soon as it is solved.
    try app.write(&host, "Angle", "40");
    try t.expect(!shows(&host, "This is not a number"));
    try t.expectEqual(40, app.angle);

    // A problem of the app, on a page that was never open. Enter submits.
    app.length = 200;
    try app.key(&host, "Enter");
    try t.expectEqual(0, app.applied);
    try t.expect(shows(&host, "Longer than the wall"));
    try app.write(&host, "Length along the wall", "8' 6 1/2");
    try t.expectEqual(102.5, app.length);
    try app.key(&host, "Enter");
    try t.expectEqual(1, app.applied);
    try app.click(&host, .button, "Cancel");
    try t.expect(app.cancelled and app.applied == 1);
}

test "a problem shows when the user leaves the field, but not in one that is off" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: App = .{};
    try app.step(&host, .none);
    try app.write(&host, "Spacing", "9'");
    try t.expect(!shows(&host, "Between 1\" and 4'"));
    try app.key(&host, "Tab");
    try t.expect(shows(&host, "Between 1\" and 4'"));
    try t.expectEqual(12, app.spacing);
    try app.click(&host, .radio, "None");
    try t.expectEqual(2, app.kind);
    try t.expect(!shows(&host, "Between 1\" and 4'"));
    try app.click(&host, .button, "OK");
    try t.expectEqual(1, app.applied);
    // Something else changed the value, such as undo.
    app.kind = 0;
    try app.write(&host, "Spacing", "x");
    app.spacing = 24;
    try app.step(&host, .none);
    try t.expectEqualStrings("2'", (try find(&host, .textbox, "Spacing")).?.value.?);
}

test "with little room, labels are above, and the page scrolls to the focus" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: App = .{ .width = 300, .height = 230 };
    try app.step(&host, .none);
    const spacing = (try find(&host, .textbox, "Spacing")).?;
    try t.expect(spacing.bounds.x < 10);
    const ok = (try find(&host, .button, "OK")).?;
    try t.expect(ok.bounds.y + ok.bounds.height <= 230);
    const before = (try find(&host, .textbox, "Angle")).?;
    try t.expect(before.bounds.y + before.bounds.height > ok.bounds.y);
    try app.step(&host, .{ .input = .{ .input = .{ .kind = .focus, .target = before.id } } });
    const after = (try find(&host, .textbox, "Angle")).?;
    try t.expect(after.bounds.y + after.bounds.height <= ok.bounds.y);
}

test "radios and sliders work by key, and colors in every way" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: App = .{ .height = 700 };
    try app.step(&host, .none);
    try app.click(&host, .radio, "Lines");
    try app.key(&host, "ArrowRight");
    try t.expectEqual(1, app.kind);
    try t.expectEqual((try find(&host, .radio, "Bricks")).?.id, host.viewer.core.focus_node.?);

    try app.click(&host, .button, "Color");
    try app.write(&host, "Hex", "#00ff00");
    try t.expectEqual([4]u8{ 0, 255, 0, 255 }, app.color);
    try app.write(&host, "Hex", "#00f");
    try t.expectEqual([4]u8{ 0, 0, 255, 255 }, app.color);
    const hue = (try find(&host, .slider, "Hue")).?;
    try app.step(&host, .{ .input = .{ .input = .{ .kind = .focus, .target = hue.id } } });
    try app.key(&host, "ArrowRight");
    try t.expect(app.color[0] > 0 and app.color[2] == 255);
    // Without color, the hue is remembered.
    const light = (try find(&host, .slider, "Saturation")).?;
    try app.step(&host, .{ .input = .{ .input = .{ .kind = .focus, .target = light.id } } });
    try app.key(&host, "Home");
    try t.expectEqual(app.color[0], app.color[2]);
    try app.key(&host, "End");
    try t.expect(app.color[0] > 0 and app.color[0] < 20 and app.color[2] == 255);
    try app.click(&host, .button, "White");
    try t.expectEqual([4]u8{ 255, 255, 255, 255 }, app.color);
}

test "lengths and units" {
    const f = w.Format.feet_inches;
    for ([_]struct { []const u8, ?f64 }{
        .{ "8' 6 1/2\"", 102.5 }, .{ "8'6.5", 102.5 },  .{ "8 ft 6 in", 102 }, .{ "6-1/2", 6.5 }, .{ "102.5", 102.5 }, .{ "1/2", 0.5 },
        .{ "8'", 96 },            .{ "-3' 2\"", -38 }, .{ "8′ 2″", 98 },      .{ "", null },     .{ "8' x", null },  .{ "'", null },
        .{ "1/0", null },         .{ "8' -2", null },   .{ "\"", null },       .{ "inf", null },  .{ "1/", null },    .{ "nan", null },
    }) |c| {
        errdefer std.debug.print("reading {s}\n", .{c[0]});
        try t.expectEqual(c[1], f.read(null, c[0]));
    }
    var buffer: [64]u8 = undefined;
    for ([_]struct { f64, []const u8 }{ .{ 102.5, "8' 6 1/2\"" }, .{ 0, "0\"" }, .{ 96, "8'" }, .{ 96.25, "8' 1/4\"" }, .{ -0.001, "0\"" }, .{ -38, "-3' 2\"" }, .{ 11.99, "1'" }, .{ 0.0625, "1/16\"" } }) |c|
        try t.expectEqualStrings(c[1], f.write(null, &buffer, c[0]));
    const mm = w.Format.unit(" mm", 1);
    try t.expectEqualStrings("12.0 mm", mm.write(null, &buffer, 12));
    try t.expectEqual(12, mm.read(null, "12MM"));
    try t.expectEqual(null, mm.read(null, "mm"));
}
