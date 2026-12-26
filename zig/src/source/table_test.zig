const std = @import("std");
const t = std.testing;
const types = @import("../core/types.zig");
const semantics = @import("../viewer/semantics.zig");
const ui_mod = @import("ui.zig");
const w = @import("widgets.zig");
const table = @import("table.zig");
const Host = ui_mod.Host;
const Ui = ui_mod.Ui;

const Row = struct { id: u32, name: [12]u8 = undefined, len: u8 = 0, price: f64, unit: usize = 0, done: bool = false };
const units = [_][]const u8{ "each", "feet" };

const App = struct {
    rows: []Row,
    order: []usize,
    sort: ?table.Sort = null,
    selected: [64]bool = @splat(false),
    current: ?usize = null,
    follow: bool = false,
    search: bool = false,
    query: [8]u8 = undefined,
    query_len: usize = 0,
    multiple: bool = false,
    menu: []const w.Item = &.{},
    command: ?usize = null,
    opened: ?usize = null,
    columns: [5]table.Column = .{
        .{ .title = "Name", .width = .{ .flex = 1 }, .min = 100 },
        .{ .title = "Price", .width = .{ .fixed = 100 }, .end = true },
        .{ .title = "Unit", .width = .{ .fixed = 90 } },
        .{ .title = "Done", .width = .{ .fixed = 80 }, .sorts = false },
        .{ .title = "Number", .width = .fit },
    },
    width: f32 = 600,
    height: f32 = 233,
    built: usize = 0,

    fn build(app: *App, ui: *Ui) void {
        ui.look(ui.parent().?).height = .{ .number = app.height };
        const field = if (app.search) w.fieldNode(ui, "find", .{ .name = "Find", .value = app.query[0..app.query_len] }) else null;
        if (field) |f| if (ui.edited(f)) |now| {
            app.query_len = @min(now.len, app.query.len);
            @memcpy(app.query[0..app.query_len], now[0..app.query_len]);
        };
        const g = table.begin(ui, "table", .{ .name = "Parts", .columns = &app.columns, .count = app.order.len, .row_height = 25, .sort = app.sort, .multiple = app.multiple, .current = if (app.follow) app.current else null, .empty = "Nothing here", .menu = app.menu, .search = field });
        app.built = g.end - g.first;
        for (g.first..g.end) |i| {
            const r = &app.rows[app.order[i]];
            _ = g.row(r.id, i, r.id < 64 and app.selected[r.id]);
            for (g.shown) |c| switch (c) {
                0 => if (g.edit(c, r.name[0..r.len])) |now| {
                    r.len = @intCast(@min(now.len, r.name.len));
                    @memcpy(r.name[0..r.len], now[0..r.len]);
                },
                1 => if (g.number(c, .{ .name = "Price", .value = r.price, .min = 0, .decimals = 2 })) |v| {
                    r.price = v;
                },
                2 => if (g.editing(c)) {
                    _ = g.cell(c);
                    defer g.endCell();
                    if (w.select(ui, "unit", .{ .name = "Unit", .labels = &units, .selected = r.unit })) |u| r.unit = u;
                } else g.text(c, units[r.unit]),
                3 => {
                    _ = g.cell(c);
                    defer g.endCell();
                    if (w.checkbox(ui, "done", .{ .label = "Done", .checked = r.done })) r.done = !r.done;
                },
                4 => g.text(c, std.fmt.allocPrint(ui.arena, "{d}", .{r.id}) catch ""),
                else => unreachable,
            };
            g.endRow();
        }
        const did = g.done();
        if (did.open) |i| app.opened = i;
        if (did.command) |i| app.command = i;
        if (did.pick) |p| {
            if (!p.toggle) app.selected = @splat(false);
            for (p.first..p.last + 1) |i| {
                const id = app.rows[app.order[i]].id;
                if (id < 64) app.selected[id] = if (p.toggle) !app.selected[id] else true;
            }
            app.current = p.at;
        }
        if (did.sort) |s| {
            const id = if (app.current) |c| app.rows[app.order[c]].id else 0;
            app.sort = s;
            std.mem.sort(usize, app.order, app, before);
            for (app.order, 0..) |r, i| if (app.current != null and app.rows[r].id == id) {
                app.current = i;
            };
        }
    }

    fn before(app: *App, a: usize, b: usize) bool {
        const x = app.rows[a].price;
        const y = app.rows[b].price;
        return if (app.sort.?.down) x > y else x < y;
    }

    fn step(app: *App, host: *Host, event: ui_mod.Event) !void {
        try host.begin(.{ .width = app.width, .height = app.height }, event);
        while (try host.next()) |ui| app.build(ui);
        _ = try host.finish();
    }

    fn key(app: *App, host: *Host, name: []const u8) !void {
        return app.keyWith(host, name, 0);
    }

    fn keyWith(app: *App, host: *Host, name: []const u8, modifiers: u32) !void {
        try app.step(host, .{ .input = .{ .input = .{ .kind = .key, .key_name = name, .modifiers = modifiers } } });
    }

    fn press(app: *App, host: *Host, x: f32, y: f32, count: u32, modifiers: u32) !void {
        try app.step(host, .{ .input = .{ .input = .{ .kind = .pointer_down, .x = x, .y = y, .click_count = count, .modifiers = modifiers } } });
        try app.step(host, .{ .input = .{ .input = .{ .kind = .pointer_up, .x = x, .y = y, .modifiers = modifiers } } });
    }

    fn write(app: *App, host: *Host, text: []const u8) !void {
        const ed = host.viewer.core.editor orelse return error.NoEditor;
        try app.step(host, .{ .input = .{ .replace = .{ .value = text, .selection = .{ .anchor = 0, .caret = ed.current.text.len } } } });
    }
};

test "a table's menu is about the selected rows" {
    var all: Test = try .init(20);
    defer all.deinit();
    const app = &all.app;
    const host = &all.host;
    app.multiple = true;
    app.menu = &.{ .{ .label = "Copy", .shortcut = "mod+c" }, .{ .label = "Remove", .shortcut = "Delete" } };
    try app.step(host, .none);
    try app.step(host, .none);
    const body = (try find(host, .grid, "Parts")).bounds;
    const at = struct {
        fn row(r: types.ComputedLayout, i: f32) [2]f32 {
            return .{ r.x + 30, r.y + 32 + 25 * i + 12 };
        }
    }.row;
    try app.press(host, at(body, 1)[0], at(body, 1)[1], 1, 0);
    try app.press(host, at(body, 3)[0], at(body, 3)[1], 1, types.Modifiers.shift);
    try t.expect(app.selected[1] and app.selected[2] and app.selected[3]);
    // On one of them, all stay selected.
    try app.step(host, .{ .menu = .{ .at = at(body, 2) } });
    try t.expect(app.selected[1] and app.selected[2] and app.selected[3]);
    _ = try find(host, .menuitem, "Copy");
    try app.key(host, "ArrowDown");
    try app.key(host, "Enter");
    try t.expectEqual(1, app.command);
    // On another, only that one.
    try app.step(host, .{ .menu = .{ .at = at(body, 5) } });
    try t.expect(!app.selected[2] and app.selected[5]);
    try app.key(host, "Escape");
    try app.keyWith(host, "c", types.Modifiers.control);
    try t.expectEqual(0, app.command);
    // With the menu key it opens under the current cell.
    try app.keyWith(host, "Home", types.Modifiers.control);
    try app.key(host, "ContextMenu");
    const box = (try find(host, .menu, "Parts")).bounds;
    const cell = (try active(host)).bounds;
    try t.expectEqual(cell.y + cell.height, box.y);
}

fn items(host: *Host) ![]const semantics.Item {
    return (try host.frame.?.snapshot()).nodes;
}

fn find(host: *Host, role: types.Role, name: []const u8) !semantics.Item {
    return semantics.find(try items(host), role, name) orelse error.NotFound;
}

/// The current cell, as a screen reader learns it.
fn active(host: *Host) !semantics.Item {
    const grid = find(host, .grid, "Parts") catch try find(host, .grid, "Tree");
    for (try items(host)) |n| if (n.id == grid.collection.?.active) return n;
    return error.NoCell;
}

const Test = struct {
    host: Host,
    app: App,

    fn init(count: usize) !Test {
        const rows = try t.allocator.alloc(Row, count);
        const order = try t.allocator.alloc(usize, count);
        for (rows, order, 0..) |*r, *o, i| {
            r.* = .{ .id = @intCast(i), .price = @floatFromInt((i * 7) % count) };
            r.len = @intCast((std.fmt.bufPrint(&r.name, "part {d}", .{i}) catch unreachable).len);
            o.* = i;
        }
        return .{ .host = try .init(t.allocator), .app = .{ .rows = rows, .order = order } };
    }

    fn deinit(self: *Test) void {
        self.host.deinit();
        t.allocator.free(self.app.rows);
        t.allocator.free(self.app.order);
    }

    fn focus(self: *Test) !void {
        const grid = try find(&self.host, .grid, "Parts");
        try self.app.step(&self.host, .{ .input = .{ .input = .{ .kind = .focus, .target = grid.id } } });
    }
};

test "a table builds only what shows, and columns share its width" {
    var all: Test = try .init(10_000);
    defer all.deinit();
    const app = &all.app;
    const host = &all.host;
    try app.step(host, .none);
    try t.expect(app.built <= 10);
    const name = try find(host, .columnheader, "Name");
    const price = try find(host, .columnheader, "Price");
    const last = try find(host, .columnheader, "Number");
    try t.expectEqual(@as(f32, 0), name.bounds.x);
    try t.expectEqual(name.bounds.x + name.bounds.width, price.bounds.x);
    try t.expectEqual(@as(f32, 100), price.bounds.width);
    // All of it is used, but for the scroll bar.
    try t.expectEqual(@as(f32, 590), last.bounds.x + last.bounds.width);
    const grid = try find(host, .grid, "Parts");
    try t.expectEqual(@as(u32, 10_001), grid.collection.?.rows);
    try t.expectEqual(@as(u32, 5), grid.collection.?.columns);

    // Narrow: columns keep their least width, and the table scrolls sideways.
    app.width = 250;
    try app.step(host, .none);
    try t.expectEqual(@as(f32, 100), (try find(host, .columnheader, "Name")).bounds.width);
    try t.expectError(error.NotFound, find(host, .columnheader, "Number"));
    try app.step(host, .{ .input = .{ .input = .{ .kind = .pointer_move, .x = 50, .y = 100 } } });
    try app.step(host, .{ .scroll = .{ 5000, 50 } });
    const end = try find(host, .columnheader, "Number");
    try t.expectApproxEqAbs(@as(f32, 250), end.bounds.x + end.bounds.width, 0.01);
    try t.expectError(error.NotFound, find(host, .columnheader, "Name"));
    const cell = try find(host, .gridcell, "3");
    try t.expectEqual(end.bounds.x + 8, cell.bounds.x);

    // Hidden columns are gone, and the others keep their numbers.
    app.columns[1].hidden = true;
    app.width = 600;
    try app.step(host, .none);
    try t.expectError(error.NotFound, find(host, .columnheader, "Price"));
    try t.expectEqual(@as(u32, 2), (try find(host, .columnheader, "Unit")).collection.?.column);
    app.order = app.order[0..0];
    defer app.order = @constCast(app.order.ptr)[0..10_000];
    try app.step(host, .none);
    try t.expectEqual(@as(usize, 0), app.built);
}

test "moving by cell, selecting and sorting" {
    var all: Test = try .init(100);
    defer all.deinit();
    const app = &all.app;
    const host = &all.host;
    try app.step(host, .none);
    try all.focus();
    try t.expectEqualStrings("part 0", (try active(host)).name);
    try app.key(host, "ArrowDown");
    try t.expectEqualStrings("part 1", (try active(host)).name);
    try t.expect(app.selected[1] and !app.selected[0]);
    try app.key(host, "ArrowRight");
    try t.expectEqualStrings("7.00", (try active(host)).name);
    try app.keyWith(host, "End", types.Modifiers.control);
    try t.expectEqual(@as(?usize, 99), app.current);
    try t.expectEqualStrings("93.00", (try active(host)).name);
    try app.key(host, "PageUp");
    try t.expectEqual(@as(?usize, 92), app.current);
    try app.keyWith(host, "Home", types.Modifiers.control);
    try app.key(host, "ArrowUp");
    try t.expectEqual(types.Role.columnheader, (try active(host)).role);

    // Sorting follows the row if the app says where it went.
    app.follow = true;
    app.current = 3;
    try app.step(host, .none);
    try t.expectEqualStrings("21.00", (try active(host)).name);
    const price = try find(host, .columnheader, "Price");
    try app.press(host, price.bounds.x + 30, price.bounds.y + 10, 1, 0);
    try t.expectEqual(table.Sort{ .column = 1 }, app.sort.?);
    try t.expectEqual(.ascending, (try find(host, .columnheader, "Price")).collection.?.sort.?);
    try t.expectEqual(@as(?usize, 21), app.current);
    _ = try find(host, .gridcell, "part 3");
    try app.key(host, "Enter");
    // This one was on the row again, in a column that can be edited.
    try app.key(host, "Escape");
    try app.press(host, price.bounds.x + 30, price.bounds.y + 10, 1, 0);
    try t.expect(app.sort.?.down);
    try t.expectEqual(@as(?usize, 78), app.current);
}

test "several rows, with the pointer and the keyboard" {
    var all: Test = try .init(30);
    defer all.deinit();
    const app = &all.app;
    const host = &all.host;
    app.multiple = true;
    try app.step(host, .none);
    const y = struct {
        fn y(i: usize) f32 {
            return 26 + 25 * @as(f32, @floatFromInt(i)) + 12;
        }
    }.y;
    try app.press(host, 30, y(1), 1, 0);
    try app.press(host, 30, y(3), 1, types.Modifiers.shift);
    try t.expectEqualSlices(bool, &.{ false, true, true, true, false }, app.selected[0..5]);
    try app.press(host, 30, y(2), 1, types.Modifiers.control);
    try t.expectEqualSlices(bool, &.{ false, true, false, true, false }, app.selected[0..5]);
    try app.keyWith(host, "ArrowDown", types.Modifiers.shift);
    try app.keyWith(host, "ArrowDown", types.Modifiers.shift);
    try t.expectEqualSlices(bool, &.{ false, false, true, true, true, false }, app.selected[0..6]);
    try app.key(host, " ");
    try t.expect(!app.selected[4]);
    try app.keyWith(host, "a", types.Modifiers.control);
    try t.expect(app.selected[0] and app.selected[29]);
    // Double click on what cannot be edited opens it.
    const number = try find(host, .columnheader, "Number");
    try app.press(host, number.bounds.x + 10, y(2), 1, 0);
    try t.expectEqual(@as(?usize, null), app.opened);
    try app.press(host, number.bounds.x + 10, y(2), 2, 0);
    try t.expectEqual(@as(?usize, 2), app.opened);
}

test "editing cells" {
    var all: Test = try .init(40);
    defer all.deinit();
    const app = &all.app;
    const host = &all.host;
    try app.step(host, .none);
    try all.focus();
    try app.key(host, "ArrowRight");
    try app.key(host, "Enter");
    try t.expectEqualStrings("0.00", host.viewer.core.editor.?.current.text);
    try app.write(host, "12.5");
    try t.expectEqual(@as(f64, 0), app.rows[0].price);
    try app.key(host, "Enter");
    try t.expectEqual(@as(f64, 12.5), app.rows[0].price);
    try t.expectEqualStrings("12.50", (try active(host)).name);
    try t.expectEqual((try find(host, .grid, "Parts")).id, host.viewer.core.focus_node.?);

    // Escape goes back, and Enter does not accept what is no price.
    try app.key(host, "Enter");
    try app.write(host, "-3");
    try app.key(host, "Enter");
    try t.expect((try find(host, .textbox, "Price")).invalid);
    _ = try find(host, .status, "At least 0.00");
    try app.key(host, "Escape");
    try t.expectError(error.NotFound, find(host, .textbox, "Price"));
    try t.expectEqual(@as(f64, 12.5), app.rows[0].price);

    // Typing starts with that character.
    try app.key(host, "7");
    try t.expectEqualStrings("7", host.viewer.core.editor.?.current.text);
    try app.step(host, .{ .input = .{ .text = .{ .value = "5" } } });
    // The row cannot scroll away meanwhile.
    try app.step(host, .{ .input = .{ .input = .{ .kind = .pointer_move, .x = 50, .y = 100 } } });
    try app.step(host, .{ .scroll = .{ 0, 500 } });
    try t.expectEqualStrings("75", (try find(host, .textbox, "Price")).value.?);
    // A click on another row keeps the text and goes there.
    try app.press(host, 30, 26 + 25 * 3 + 5, 1, 0);
    try t.expectEqual(@as(f64, 75), app.rows[0].price);
    try t.expectEqualStrings("part 3", (try active(host)).name);
    try t.expectEqual((try find(host, .grid, "Parts")).id, host.viewer.core.focus_node.?);

    // Any control can be in a cell: here a choice, and one that always shows.
    try app.key(host, "ArrowRight");
    try app.key(host, "ArrowRight");
    try app.key(host, "F2");
    try t.expectEqual((try find(host, .combobox, "Unit")).id, host.viewer.core.focus_node.?);
    try app.key(host, "ArrowDown");
    try app.key(host, "ArrowDown");
    try app.key(host, "Enter");
    try t.expectEqual(@as(usize, 1), app.rows[3].unit);
    try app.key(host, "Escape");
    try t.expectError(error.NotFound, find(host, .combobox, "Unit"));
    try t.expectEqualStrings("feet", (try active(host)).name);
    try app.key(host, "ArrowRight");
    try app.key(host, "Enter");
    try app.key(host, " ");
    try app.step(host, .{ .input = .{ .input = .{ .kind = .key, .key_name = " ", .phase = .release } } });
    try t.expect(app.rows[3].done);
    try app.key(host, "Escape");
    try t.expectEqual((try find(host, .grid, "Parts")).id, host.viewer.core.focus_node.?);
}

test "changing the width of columns" {
    var all: Test = try .init(40);
    defer all.deinit();
    const app = &all.app;
    const host = &all.host;
    try app.step(host, .none);
    const grip = try find(host, .separator, "Width of Price");
    const x = grip.bounds.x + 4;
    try app.step(host, .{ .input = .{ .input = .{ .kind = .pointer_down, .x = x, .y = 10 } } });
    for ([_]f32{ 20, 30 }) |by| try app.step(host, .{ .input = .{ .input = .{ .kind = .pointer_move, .x = x + by, .y = 10 } } });
    try t.expectEqual(@as(f32, 130), (try find(host, .columnheader, "Price")).bounds.width);
    try app.step(host, .{ .input = .{ .input = .{ .kind = .pointer_move, .x = 0, .y = 10 } } });
    try app.step(host, .{ .input = .{ .input = .{ .kind = .pointer_up, .x = 0, .y = 10 } } });
    try t.expectEqual(@as(f32, 48), (try find(host, .columnheader, "Price")).bounds.width);
    try t.expectEqual(@as(?table.Sort, null), app.sort);
    // A double click fits it to its text again.
    const now = try find(host, .separator, "Width of Price");
    try app.press(host, now.bounds.x + 4, 10, 1, 0);
    try app.press(host, now.bounds.x + 4, 10, 2, 0);
    try t.expect((try find(host, .columnheader, "Price")).bounds.width > 60);
    // And the keyboard can do it, from the header.
    try all.focus();
    try app.key(host, "ArrowUp");
    try app.key(host, "ArrowRight");
    const before = (try active(host)).bounds.width;
    try app.keyWith(host, "ArrowRight", types.Modifiers.shift);
    try t.expectEqual(before + 8, (try active(host)).bounds.width);
}

test "a search field moves the table and names its current row" {
    var all: Test = try .init(100);
    defer all.deinit();
    const app = &all.app;
    const host = &all.host;
    app.search = true;
    app.follow = true;
    try app.step(host, .none);
    try app.step(host, try host.read(.{ .kind = "focus", .target = (try find(host, .textbox, "Find")).id }));
    const field = host.viewer.core.focus_node.?;
    try app.key(host, "ArrowDown");
    const first = app.current.?;
    try app.key(host, "ArrowDown");
    try t.expectEqual(first + 1, app.current.?);
    try app.key(host, "PageDown");
    try t.expect(app.current.? > first + 4);
    // Typing still goes to the field, which kept the focus.
    try app.step(host, .{ .input = .{ .text = .{ .value = "a" } } });
    try t.expectEqual(field, host.viewer.core.focus_node.?);
    try t.expectEqualStrings("a", host.viewer.core.editor.?.current.text);
    try app.step(host, .none);
    const info = (try find(host, .textbox, "Find")).collection.?;
    try t.expectEqual((try active(host)).id, info.active);
    try t.expectEqual((try find(host, .grid, "Parts")).id, info.controls);
    try app.key(host, "Enter");
    // This table is edited in place, so Enter goes into the cell.
    try t.expect(app.opened == null and host.viewer.core.focus_node.? != field);
}

const Tree = struct {
    // Two rows with others in them, the second of these with one more.
    const all = [_]struct { name: []const u8, level: u16, parent: ?usize = null, branch: bool = false }{
        .{ .name = "a", .level = 0, .branch = true },
        .{ .name = "a1", .level = 1, .parent = 0 },
        .{ .name = "a2", .level = 1, .parent = 0, .branch = true },
        .{ .name = "a2x", .level = 2, .parent = 2 },
        .{ .name = "b", .level = 0, .branch = true },
        .{ .name = "b1", .level = 1, .parent = 4 },
    };
    open: [all.len]bool = @splat(true),
    current: usize = 0,
    tracks: bool = false,
    changed: ?[]const u8 = null,
    buffer: [8]u8 = undefined,

    fn shown(app: *const Tree, i: usize) bool {
        const parent = all[i].parent orelse return true;
        return app.open[parent] and app.shown(parent);
    }

    fn build(app: *Tree, ui: *Ui) void {
        ui.look(ui.parent().?).height = .{ .number = 233 };
        var rows: [all.len]usize = undefined;
        var outline: [all.len]table.Outline = undefined;
        var n: usize = 0;
        for (all, 0..) |r, i| if (app.shown(i)) {
            rows[n] = i;
            outline[n] = .{ .level = r.level, .branch = r.branch, .open = app.open[i] };
            n += 1;
        };
        const at = std.mem.indexOfScalar(usize, rows[0..n], app.current);
        const g = table.begin(ui, "table", .{ .name = "Tree", .columns = &.{ .{ .title = "Name", .width = .{ .fixed = 200 } }, .{ .title = "Level", .width = .{ .fixed = 90 } } }, .count = n, .row_height = 25, .outline = outline[0..n], .current = if (app.tracks) at else null });
        for (g.first..g.end) |i| {
            _ = g.row(rows[i], i, rows[i] == app.current);
            if (g.edit(0, all[rows[i]].name)) |now| app.changed = std.fmt.bufPrint(&app.buffer, "{s}", .{now}) catch null;
            g.text(1, std.fmt.allocPrint(ui.arena, "{d}", .{outline[i].level}) catch "");
            g.endRow();
        }
        const did = g.done();
        if (did.pick) |p| app.current = rows[p.at];
        if (did.branch) |b| app.open[rows[b.row]] = b.open;
    }

    fn step(app: *Tree, host: *Host, event: ui_mod.Event) !void {
        try host.begin(.{ .width = 600, .height = 233 }, event);
        while (try host.next()) |ui| app.build(ui);
        _ = try host.finish();
    }

    fn key(app: *Tree, host: *Host, name: []const u8) !void {
        try app.step(host, .{ .input = .{ .input = .{ .kind = .key, .key_name = name } } });
    }

    /// Click the arrow of the row at this place.
    fn arrow(app: *Tree, host: *Host, place: f32, level: f32) !void {
        const x = 8 + 20 * level + 10;
        const y = 26 + 25 * place + 12;
        try app.step(host, .{ .input = .{ .input = .{ .kind = .pointer_down, .x = x, .y = y, .click_count = 1 } } });
        try app.step(host, .{ .input = .{ .input = .{ .kind = .pointer_up, .x = x, .y = y } } });
    }

    fn has(host: *Host, name: []const u8) bool {
        _ = find(host, .gridcell, name) catch return false;
        return true;
    }
};

test "rows open and close with their arrow, and the current row stays" {
    for ([_]bool{ false, true }) |tracks| {
        var host = try Host.init(t.allocator);
        defer host.deinit();
        var app: Tree = .{ .tracks = tracks };
        try app.step(&host, .none);
        try app.arrow(&host, 2, 1);
        try t.expect(!app.open[2] and !Tree.has(&host, "a2x") and Tree.has(&host, "b1"));
        try t.expectEqual(0, app.current); // An arrow selects nothing.
        // Down to b, which moves up and down as rows above it close and open.
        for (0..3) |_| try app.key(&host, "ArrowDown");
        try t.expectEqualStrings("b", (try active(&host)).name);
        try app.arrow(&host, 0, 0);
        try t.expectEqualStrings("b", (try active(&host)).name);
        try app.arrow(&host, 0, 0);
        try t.expectEqualStrings("b", (try active(&host)).name);
        // What was open inside is as before.
        try t.expect(Tree.has(&host, "a2") and !Tree.has(&host, "a2x"));
        // A row that closes takes the place of the current one inside it.
        try app.key(&host, "ArrowUp");
        try t.expectEqualStrings("a2", (try active(&host)).name);
        try app.arrow(&host, 0, 0);
        try t.expectEqualStrings("a", (try active(&host)).name);
        try t.expectEqual(0, app.current);
    }
}

test "Left and Right open, close and go to the parent, and then move by cell" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: Tree = .{};
    try app.step(&host, .none);
    try app.key(&host, "Tab");
    for (0..3) |_| try app.key(&host, "ArrowDown");
    try t.expectEqualStrings("a2x", (try active(&host)).name);
    try app.key(&host, "ArrowLeft");
    try t.expectEqualStrings("a2", (try active(&host)).name);
    try app.key(&host, "ArrowLeft");
    try t.expect(!app.open[2]);
    try app.key(&host, "ArrowRight");
    try t.expect(app.open[2]);
    try app.key(&host, "ArrowRight");
    try t.expectEqualStrings("1", (try active(&host)).name);
    try app.key(&host, "ArrowLeft");
    try t.expectEqualStrings("a2", (try active(&host)).name);
    try t.expect(app.open[2]);
}

test "an arrow keeps what is being typed, and a screen reader hears the levels" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var app: Tree = .{};
    try app.step(&host, .none);
    try app.key(&host, "Tab");
    try app.key(&host, "ArrowDown");
    try app.key(&host, "Enter");
    const ed = host.viewer.core.editor orelse return error.NoEditor;
    try app.step(&host, .{ .input = .{ .replace = .{ .value = "new", .selection = .{ .anchor = 0, .caret = ed.current.text.len } } } });
    try app.arrow(&host, 4, 0);
    try t.expectEqualStrings("new", app.changed.?);
    try t.expect(!app.open[4]);

    const grid = try find(&host, .grid, "Tree");
    try t.expect(grid.collection.?.branch);
    const button = try find(&host, .button, "Open");
    try t.expect(!button.expanded);
}
