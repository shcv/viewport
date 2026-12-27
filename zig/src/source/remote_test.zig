//! The remote viewer must show what an in-process host shows.
const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const wire = @import("../core/wire.zig");
const encoding = @import("../core/encoding.zig");
const embedded = @import("../viewer/embedded.zig");
const interaction = @import("../viewer/interaction.zig");
const widgets = @import("widgets.zig");
const semantics = @import("../viewer/semantics.zig");
const Screen = @import("../viewer/remote.zig").Screen;
const remote = @import("remote.zig");
const remote_app = @import("remote_app.zig");
const ui_mod = @import("ui.zig");
const w = @import("widgets.zig");
const Host = ui_mod.Host;
const UNKEYED = ui_mod.UNKEYED;
const App = remote_app.App;
const Build = *const fn (*anyopaque, *ui_mod.Ui) void;

/// An app and its viewer, with the bytes between them passed by hand, and if
/// wanted the same app in process, fed the same events.
const Link = struct {
    host: Host,
    session: remote.Session,
    screen: Screen,
    app_bytes: usize = 0,
    viewer_bytes: std.ArrayList(u8) = .empty,

    fn create(ctx: *anyopaque, build: Build) !*Link {
        const self = try t.allocator.create(Link);
        errdefer t.allocator.destroy(self);
        self.host = try Host.init(t.allocator);
        self.screen = try Screen.init(t.allocator, 800, 600);
        self.session = .init(t.allocator, &self.host, .{ .width = 800, .height = 600 }, ctx, build);
        self.app_bytes = 0;
        self.viewer_bytes = .empty;
        try self.session.start();
        try self.deliver();
        try self.screen.environment(&self.viewer_bytes);
        try self.answer();
        return self;
    }

    fn destroy(self: *Link) void {
        self.session.deinit();
        self.screen.deinit();
        self.host.deinit();
        self.viewer_bytes.deinit(t.allocator);
        t.allocator.destroy(self);
    }

    /// Everything the app has written reaches the viewer.
    fn deliver(self: *Link) !void {
        var left: []const u8 = self.session.out.items;
        self.app_bytes += left.len;
        while (left.len > 0) {
            const f = wire.decodeFrame(left) orelse return error.BadFrame;
            try self.screen.apply(f.header, f.payload);
            left = left[wire.HEADER_SIZE + f.payload.len ..];
        }
        self.session.out.clearRetainingCapacity();
    }

    /// And everything the viewer has to say reaches the app, and back again.
    fn answer(self: *Link) !void {
        try self.screen.flush(&self.viewer_bytes);
        var left: []const u8 = self.viewer_bytes.items;
        while (left.len > 0) {
            const f = wire.decodeFrame(left) orelse return error.BadFrame;
            try self.session.receive(f.header, f.payload);
            left = left[wire.HEADER_SIZE + f.payload.len ..];
        }
        self.viewer_bytes.clearRetainingCapacity();
        try self.deliver();
    }
};

const Script = struct {
    link: *Link,
    direct: Host,
    there: App,
    here: App,
    width: f32 = 800,
    height: f32 = 600,
    steps: usize = 0,
    /// Steps after which the app had moved the focus and the viewer had to be
    /// told by hand, which the protocol cannot do.
    moved: usize = 0,

    fn init(rows: usize) !*Script {
        const self = try t.allocator.create(Script);
        self.* = .{ .link = undefined, .direct = try Host.init(t.allocator), .there = try App.init(t.allocator, rows), .here = try App.init(t.allocator, rows) };
        self.link = try Link.create(&self.there, App.build);
        try self.local(.none);
        try self.compare(false);
        return self;
    }

    fn deinit(self: *Script) void {
        self.link.destroy();
        self.direct.deinit();
        self.there.deinit(t.allocator);
        self.here.deinit(t.allocator);
        t.allocator.destroy(self);
    }

    fn local(self: *Script, event: ui_mod.Event) !void {
        try self.direct.begin(.{ .width = self.width, .height = self.height, .ahead = remote.AHEAD }, event);
        while (try self.direct.next()) |ui| App.build(&self.here, ui);
        _ = try self.direct.finish();
    }

    fn step(self: *Script, event: interaction.Event) !void {
        try self.local(.{ .input = event });
        _ = try self.link.screen.input(event);
        try self.link.answer();
        try self.compare(true);
    }

    fn pointer(self: *Script, kind: types.InputKind, x: f32, y: f32, count: u32) !void {
        try self.step(.{ .input = .{ .kind = kind, .x = x, .y = y, .buttons = if (kind == .pointer_down) 1 else 0, .click_count = count } });
    }

    fn move(self: *Script, x: f32, y: f32) !void {
        try self.pointer(.pointer_move, x, y, 1);
    }

    /// The middle of an element, as the viewer shows it.
    fn where(self: *Script, role: types.Role, name: []const u8) ![2]f32 {
        const item = semantics.find((try self.link.screen.snapshot()).nodes, role, name) orelse return error.NotFound;
        return .{ item.bounds.x + item.bounds.width / 2, item.bounds.y + item.bounds.height / 2 };
    }

    fn click(self: *Script, role: types.Role, name: []const u8) !void {
        const x, const y = try self.where(role, name);
        try self.move(x, y);
        try self.pointer(.pointer_down, x, y, 1);
        try self.pointer(.pointer_up, x, y, 1);
    }

    fn key(self: *Script, name: []const u8, modifiers: u32) !void {
        try self.step(.{ .input = .{ .kind = .key, .key_name = name, .modifiers = modifiers } });
    }

    fn write(self: *Script, text: []const u8) !void {
        try self.step(.{ .text = .{ .value = text } });
    }

    fn scroll(self: *Script, dx: f32, dy: f32) !void {
        try self.local(.{ .scroll = .{ dx, dy } });
        try self.link.screen.scroll(dx, dy);
        try self.link.answer();
        try self.compare(true);
    }

    fn resize(self: *Script, width: u32, height: u32) !void {
        self.width = @floatFromInt(width);
        self.height = @floatFromInt(height);
        try self.local(.none);
        try self.link.screen.resize(width, height, &self.link.viewer_bytes);
        try self.link.answer();
        try self.compare(false);
    }

    fn theme(self: *Script, dark: bool) !void {
        try self.direct.viewer.setDark(dark);
        try self.local(.none);
        try self.link.screen.setDark(dark);
        try self.link.answer();
        try self.compare(false);
    }

    /// Tell the viewer where the app has put the focus, if it has moved it.
    fn follow(self: *Script) !void {
        const app = &self.link.host.viewer.core;
        const wanted: ?u32 = if (app.focus_node) |id| self.link.session.sender.wireId(id) else null;
        if (wanted == self.link.screen.viewer.core.focus_node) return;
        self.moved += 1;
        try self.link.screen.focus(wanted, false);
    }

    fn compare(self: *Script, follow_focus: bool) !void {
        self.steps += 1;
        errdefer std.debug.print("after step {d}\n", .{self.steps});
        if (follow_focus) try self.follow();
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        try same(arena.allocator(), &self.direct.frame.?, try self.link.screen.snapshot(), &self.link.screen);
        // The data behind them is the same too.
        try t.expectEqual(self.here.count, self.there.count);
        try t.expectEqualStrings(self.here.name.get(), self.there.name.get());
        try t.expectEqualStrings(self.here.title.get(), self.there.title.get());
        try t.expectEqual(self.here.dialog, self.there.dialog);
        try t.expectEqual(self.here.selected, self.there.selected);
        try t.expectEqualSlices(u32, self.here.order, self.there.order);
    }
};

/// Elements without keys have other numbers on the wire. Number them by where
/// they appear.
fn plain(a: Allocator, snapshot: embedded.Snapshot) ![]const u8 {
    var ids: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const items = try a.dupe(semantics.Item, snapshot.nodes);
    for (items, 0..) |*item, i| if (item.id >= UNKEYED) {
        try ids.put(a, item.id, UNKEYED + @as(u32, @intCast(i)));
    };
    for (items) |*item| {
        item.id = ids.get(item.id) orelse item.id;
        if (item.parent) |p| item.parent = ids.get(p) orelse p;
        if (item.collection) |*info| info.active = ids.get(info.active) orelse info.active;
    }
    var state = snapshot;
    state.nodes = items;
    return std.json.Stringify.valueAlloc(a, state, .{});
}

/// The same elements, focus and caret, and the same pixels to draw.
pub fn same(a: Allocator, direct: *embedded.Frame, shown: embedded.Snapshot, screen: *Screen) !void {
    try t.expectEqualStrings(try plain(a, try direct.snapshot()), try plain(a, shown));
    const x = try direct.drawList(1);
    const y = try screen.drawList(1);
    try t.expectEqual(x.rect_count, y.rect_count);
    try t.expectEqual(x.glyph_count, y.glyph_count);
    try t.expectEqual(x.layer_count, y.layer_count);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(x.rects[0..x.rect_count]), std.mem.sliceAsBytes(y.rects[0..y.rect_count]));
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(x.glyphs[0..x.glyph_count]), std.mem.sliceAsBytes(y.glyphs[0..y.glyph_count]));
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(x.layers[0..x.layer_count]), std.mem.sliceAsBytes(y.layers[0..y.layer_count]));
}

test "a viewer across a connection shows what the app shows, step by step" {
    const s = try Script.init(remote_app.ROWS);
    defer s.deinit();

    // Buttons, hover and press.
    try s.click(.button, "Add");
    try s.click(.button, "Add");
    try s.click(.button, "Reset");
    try t.expectEqual(@as(u32, 0), s.there.count);
    try s.click(.button, "Add");
    const x, const y = try s.where(.button, "Add");
    try s.pointer(.pointer_down, x, y, 1);
    try s.move(1, 1);
    try s.pointer(.pointer_up, 1, 1, 1);
    try t.expectEqual(@as(u32, 1), s.there.count);

    // Typing, editing keys, selection and undo, all in the viewer's editor.
    try s.click(.textbox, "Name");
    for ([_][]const u8{ "A", "d", "a", "x" }) |c| try s.write(c);
    try s.key("Backspace", 0);
    try s.key("Home", 0);
    try s.key("Backspace", 0);
    try s.key("Delete", 0);
    try s.write("A");
    try s.key("End", 0);
    try s.key("ArrowLeft", types.Modifiers.shift);
    try s.write("a");
    try s.key("z", types.Modifiers.control);
    try s.key("y", types.Modifiers.control);
    try s.key("Enter", 0);
    try s.step(.{ .preedit = .{ .value = "に" } });
    try s.step(.{ .preedit = .{ .value = "" } });
    try t.expectEqualStrings("Ada", s.there.name.get());

    // Tab and the keyboard.
    try s.key("Tab", 0);
    try s.key(" ", 0);
    try s.step(.{ .input = .{ .kind = .key, .key_name = " ", .phase = .release } });
    try t.expect(s.there.verbose);
    try s.key("Tab", types.Modifiers.shift);
    try s.key("Tab", types.Modifiers.shift);
    // Tab went back to "Settings". Open its dialog with the keyboard.
    try s.key("Enter", 0);
    try t.expect(s.there.dialog);
    try s.key("Escape", 0);
    try t.expect(!s.there.dialog);

    // The dialog: it takes the focus, holds it, and gives it back.
    try s.click(.button, "Settings");
    try t.expect(s.there.dialog);
    try s.write("Walls");
    try s.key("Tab", 0);
    try s.key("Tab", 0);
    try s.key("Escape", 0);
    try t.expect(!s.there.dialog);
    try t.expectEqualStrings("Walls", s.there.title.get());
    try s.click(.button, "Settings");
    try s.click(.button, "Close");
    try s.click(.button, "Settings");
    try s.move(5, 300);
    try s.pointer(.pointer_down, 5, 300, 1);
    try s.pointer(.pointer_up, 5, 300, 1);
    const before_table = s.moved;
    // Everything so far needed nothing but what the protocol carries.
    try t.expectEqual(@as(usize, 0), before_table);

    // The table: a row, the wheel, the keyboard, and sorting.
    const row = try s.where(.gridcell, "Part 2");
    try s.move(row[0], row[1]);
    try s.pointer(.pointer_down, row[0], row[1], 1);
    try s.pointer(.pointer_up, row[0], row[1], 1);
    try t.expectEqual(@as(?u32, 2), s.there.selected);
    try s.scroll(0, 32);
    try s.scroll(0, 32);
    try s.scroll(0, 320);
    try s.scroll(0, -64);
    try s.scroll(0, 1_000_000);
    try s.scroll(0, 40_000_000);
    try s.scroll(0, -40_000_000);
    try s.key("ArrowDown", 0);
    try s.key("PageDown", 0);
    try s.key("PageDown", 0);
    try s.key("End", types.Modifiers.control);
    try s.key("Home", types.Modifiers.control);
    try s.click(.columnheader, "Price");
    try s.click(.columnheader, "Price");
    try t.expect(s.there.sort.?.down);
    try s.scroll(0, 96);

    // The window and the theme.
    try s.resize(480, 420);
    try s.scroll(200, 0);
    try s.resize(1000, 700);
    try s.theme(true);
    try s.click(.button, "Settings");
    try s.theme(false);
    try s.key("Escape", 0);
    // Only the click on a row, which focuses the table, needed the viewer to
    // be told where the app put the focus.
    try t.expectEqual(@as(usize, 1), s.moved);
}

test "scrolling while answers are on their way loses nothing" {
    var app = try App.init(t.allocator, 1000);
    defer app.deinit(t.allocator);
    const link = try Link.create(&app, App.build);
    defer link.destroy();
    var there: f32 = 0;
    const snapshot = try link.screen.snapshot();
    const grid = semantics.find(snapshot.nodes, .grid, "Parts").?;
    const x = grid.bounds.x + 40;
    const y = grid.bounds.y + 200;
    _ = try link.screen.input(.{ .input = .{ .kind = .pointer_move, .x = x, .y = y } });
    try link.answer();
    // Five turns of the wheel before the app answers the first.
    var held: [5][]u8 = undefined;
    for (&held) |*bytes| {
        try link.screen.scroll(0, 48);
        try link.screen.flush(&link.viewer_bytes);
        bytes.* = try link.viewer_bytes.toOwnedSlice(t.allocator);
    }
    var replies: [5][]u8 = undefined;
    for (held, &replies) |bytes, *reply| {
        defer t.allocator.free(bytes);
        const f = wire.decodeFrame(bytes).?;
        try link.session.receive(f.header, f.payload);
        reply.* = try link.session.out.toOwnedSlice(t.allocator);
    }
    // One reply arrives, then one more turn, then the rest.
    for (replies, 0..) |bytes, i| {
        defer t.allocator.free(bytes);
        try link.session.out.appendSlice(t.allocator, bytes);
        try link.deliver();
        if (i == 0) {
            try link.screen.scroll(0, 48);
            try link.screen.flush(&link.viewer_bytes);
        }
    }
    try link.answer();
    var it = link.screen.mirror.tree.node_index.valueIterator();
    while (it.next()) |node| if (node.*.node_type == .scroll) {
        there = @max(there, remote.offsets(node.*)[1]);
    };
    try t.expectEqual(@as(f32, 6 * 48), there);
}

/// A field whose app takes only digits.
/// Where the viewer shows the only scroll area that goes down, and where the
/// app last said it was.
fn place(screen: *Screen) [2]f32 {
    var out: [2]f32 = .{ 0, 0 };
    for ([_]*const types.RenderTree{ &screen.frame.?.tree, &screen.mirror.tree }, &out) |tree, *y| {
        var it = tree.node_index.valueIterator();
        while (it.next()) |node| if (node.*.node_type == .scroll) {
            y.* = @max(y.*, remote.offsets(node.*)[1]);
        };
    }
    return out;
}

test "the viewer scrolls before the app answers, as far as there are rows" {
    var app = try App.init(t.allocator, 1000);
    defer app.deinit(t.allocator);
    const link = try Link.create(&app, App.build);
    defer link.destroy();
    const screen = &link.screen;
    const row = semantics.find((try screen.snapshot()).nodes, .gridcell, "Part 2").?.bounds;
    _ = try screen.input(.{ .input = .{ .kind = .pointer_move, .x = row.x + 9, .y = row.y + 9 } });
    try link.answer();

    // Every part of a movement shows at once, and is right under the pointer.
    for (1..5) |i| {
        try screen.scroll(0, 10);
        try t.expectEqual([2]f32{ @floatFromInt(10 * i), 0 }, place(screen));
    }
    try t.expectEqual(row.y - 40, semantics.find((try screen.snapshot()).nodes, .gridcell, "Part 2").?.bounds.y);
    // Beyond what the app has built it shows that there are rows, and no more
    // than that: nobody can use them, or read them out.
    const cells = (try screen.snapshot()).nodes.len;
    try screen.scroll(0, 5000);
    try t.expectEqual([2]f32{ 5040, 0 }, place(screen));
    try fills(screen);
    const body = scrollArea(screen);
    try t.expectEqual(@as(usize, @intFromFloat(@ceil((5040 + body.computed_layout.?.height) / 32) - @floor(5040.0 / 32.0))), screen.placeholders);
    try t.expect((try screen.snapshot()).nodes.len <= cells);
    try t.expect(semantics.find((try screen.snapshot()).nodes, .gridcell, "Part 157") == null);
    // One message has all of it, and the answer is where it was going.
    try link.answer();
    try t.expectEqual([2]f32{ 5040, 5040 }, place(screen));
    try t.expectEqual(@as(usize, 0), screen.placeholders);
    // Back up, and past the start.
    try screen.scroll(0, -100);
    try t.expectEqual([2]f32{ 4940, 5040 }, place(screen));
    try link.answer();
    for ([_]f32{ -400, -2000, -9000 }, [_]f32{ 4540, 2540, 0 }) |by, to| {
        try screen.scroll(0, by);
        try t.expectEqual([2]f32{ to, 4940 }, place(screen));
        try fills(screen);
        try t.expect(screen.placeholders > 0);
    }
    try link.answer();
    try t.expectEqual([2]f32{ 0, 0 }, place(screen));
    // At the very end there is nothing after the last row.
    try screen.scroll(0, 1e6);
    try fills(screen);
    const end = scrollArea(screen);
    const last = end.children.getLast().computed_layout.?;
    const r = end.computed_layout.?;
    try t.expectEqual(r.y + r.height, last.y + last.height);
    try link.answer();
    try t.expectEqual(@as(usize, 0), screen.placeholders);
}

fn scrollArea(screen: *Screen) *types.RenderNode {
    var it = screen.frame.?.tree.node_index.valueIterator();
    while (it.next()) |node| if (node.*.props.role == .rowgroup) return node.*;
    unreachable;
}

/// Rows of the right height cover the whole area, without holes.
fn fills(screen: *Screen) !void {
    const area = scrollArea(screen);
    const r = area.computed_layout.?;
    var y = r.y;
    for (area.children.items) |row| {
        const at = row.computed_layout.?;
        if (at.y + at.height <= r.y or at.y >= r.y + r.height) continue;
        try t.expect(at.y <= y);
        try t.expectEqual(@as(f32, 32), at.height);
        y = at.y + at.height;
    }
    try t.expect(y >= r.y + r.height);
}

const wide_columns: [30]@import("table.zig").Column = @splat(.{ .title = "Column", .width = .{ .fixed = 100 } });

fn buildWide(_: *anyopaque, ui: *ui_mod.Ui) void {
    const table = @import("table.zig");
    const it = table.begin(ui, "wide", .{ .name = "Wide", .columns = &wide_columns, .count = 500 });
    for (it.first..it.end) |i| {
        _ = it.row(i, i, false);
        for (it.shown) |c| it.text(c, std.fmt.allocPrint(ui.arena, "{d}/{d}", .{ i, c }) catch "");
        it.endRow();
    }
    _ = it.done();
}

test "a table moves in any direction, with its header" {
    var nothing: u8 = 0;
    const link = try Link.create(&nothing, buildWide);
    defer link.destroy();
    const screen = &link.screen;
    _ = try screen.input(.{ .input = .{ .kind = .pointer_move, .x = 300, .y = 300 } });
    try link.answer();
    const find = struct {
        fn at(s: *Screen, role: types.Role, name: []const u8, nth: usize) !types.ComputedLayout {
            var left = nth;
            for ((try s.snapshot()).nodes) |item| if (item.role == role and std.mem.eql(u8, item.name, name)) {
                if (left == 0) return item.bounds;
                left -= 1;
            };
            return error.NotFound;
        }
    }.at;
    const cell = try find(screen, .gridcell, "3/2", 0);
    const head = try find(screen, .columnheader, "Column", 2);
    try screen.scroll(70, 45);
    // The app has heard nothing yet.
    const cell_now = try find(screen, .gridcell, "3/2", 0);
    const head_now = try find(screen, .columnheader, "Column", 2);
    try t.expectEqual([2]f32{ cell.x - 70, cell.y - 45 }, .{ cell_now.x, cell_now.y });
    try t.expectEqual([2]f32{ head.x - 70, head.y }, .{ head_now.x, head_now.y });
    try link.answer();
    try t.expectEqual(cell_now, try find(screen, .gridcell, "3/2", 0));
    try t.expectEqual(head_now, try find(screen, .columnheader, "Column", 2));

    // Too far to the side it waits with the last column at the edge, header and all.
    try screen.scroll(1500, 0);
    const edge = scrollArea(screen);
    const last = edge.children.items[0].children.getLast().computed_layout.?;
    try t.expectEqual(edge.computed_layout.?.x + edge.computed_layout.?.width, last.x + last.width + 8);
    var it = screen.frame.?.tree.node_index.valueIterator();
    const clip = while (it.next()) |n| {
        if (n.*.extra.scroll_left_with == edge.id) break n.*;
    } else return error.NotTied;
    const title = clip.children.items[0].children.getLast().computed_layout.?;
    try t.expectEqual(last.x - 8, title.x);
    try link.answer();
    try t.expectEqual(@as(f32, 1570), remote.offsets(scrollArea(screen))[0]);
}

/// A list that does not move while it is locked, and counts what it is asked.
const Locked = struct {
    locked: bool = false,
    offset: f64 = 0,
    frames: u32 = 0,

    fn build(ctx: *anyopaque, ui: *ui_mod.Ui) void {
        const self: *Locked = @ptrCast(@alignCast(ctx));
        self.frames += 1;
        const node = ui.begin("list", .scroll, .{ .height = .{ .number = 100 } });
        for (0..20) |i| ui.add(i, .box, .{ .height = .{ .number = 32 } }).props.name = "row";
        ui.end();
        var to = self.offset;
        if (ui.scrolled(node, &to, 540) and !self.locked) self.offset = to;
        node.props.scroll_top = @floatCast(self.offset);
    }
};

test "a guess gives way to the app, also when the app stays where it was" {
    var app: Locked = .{ .locked = true };
    const link = try Link.create(&app, Locked.build);
    defer link.destroy();
    const screen = &link.screen;
    _ = try screen.input(.{ .input = .{ .kind = .pointer_move, .x = 20, .y = 20 } });
    try link.answer();
    try screen.scroll(0, 50);
    try t.expectEqual([2]f32{ 50, 0 }, place(screen));
    // Something else changes first. That is no answer to this.
    try link.session.step(.none, null);
    try link.deliver();
    try t.expectEqual([2]f32{ 50, 0 }, place(screen));
    try link.answer();
    try t.expectEqual([2]f32{ 0, 0 }, place(screen));
    // The next movement counts from there.
    app.locked = false;
    try screen.scroll(0, 30);
    try link.answer();
    try t.expectEqual([2]f32{ 30, 30 }, place(screen));

    // An app that does not say what it answers is not guessed about.
    screen.answers = false;
    try screen.scroll(0, 30);
    try t.expectEqual([2]f32{ 30, 30 }, place(screen));
}

test "a viewer far away asks for more rows, in the direction it goes" {
    var app = try App.init(t.allocator, 1000);
    defer app.deinit(t.allocator);
    const link = try Link.create(&app, App.build);
    defer link.destroy();
    const screen = &link.screen;
    screen.now = 0;
    _ = try screen.input(.{ .input = .{ .kind = .pointer_move, .x = 100, .y = 400 } });
    try screen.environment(&link.viewer_bytes);
    screen.now = 200;
    try link.answer();
    try t.expectEqual(@as(f64, 200), screen.round_trip);
    for (0..40) |_| {
        screen.now.? += 16;
        try screen.scroll(0, 64);
        try link.answer();
    }
    // Four units per millisecond, for 200 ms and half as much again, less what
    // the quick answers since have taken off the round trip.
    screen.round_trip = 200;
    screen.now.? += 16;
    try screen.scroll(0, 64);
    try link.answer();
    const reach = link.host.reach.ahead[1];
    try t.expectEqual(@as(f32, 0), reach[0]);
    try t.expect(reach[1] > 1100 and reach[1] <= 1201);
    // No more than some windows, whatever a viewer says.
    screen.round_trip = 1e12;
    try screen.scroll(0, -64);
    try link.answer();
    try t.expectEqual([2]f32{ 2400, 0 }, link.host.reach.ahead[1]);
}

const Digits = struct {
    text: [16]u8 = undefined,
    len: usize = 0,

    fn build(ctx: *anyopaque, ui: *ui_mod.Ui) void {
        const self: *Digits = @ptrCast(@alignCast(ctx));
        if (w.field(ui, "n", .{ .name = "Number", .value = self.text[0..self.len] })) |v| {
            for (v) |c| if (!std.ascii.isDigit(c)) return;
            self.len = @min(v.len, self.text.len);
            @memcpy(self.text[0..self.len], v[0..self.len]);
        }
    }
};

/// A field with a hint that goes away once enough is typed.
const Hint = struct {
    text: [16]u8 = undefined,
    len: usize = 0,

    fn build(ctx: *anyopaque, ui: *ui_mod.Ui) void {
        const self: *Hint = @ptrCast(@alignCast(ctx));
        const hint: ?[]const u8 = if (self.len < 2) "Too short" else null;
        if (w.field(ui, "n", .{ .name = "Name", .value = self.text[0..self.len], .description = hint })) |v| {
            self.len = @min(v.len, self.text.len);
            @memcpy(self.text[0..self.len], v[0..self.len]);
        }
    }
};

fn typed(link: *Link) []const u8 {
    return link.screen.viewer.core.editor.?.current.text;
}

fn press(link: *Link, role: types.Role, name: []const u8) !void {
    const item = semantics.find((try link.screen.snapshot()).nodes, role, name).?;
    const x, const y = .{ item.bounds.x + 4, item.bounds.y + 4 };
    _ = try link.screen.input(.{ .input = .{ .kind = .pointer_down, .x = x, .y = y, .buttons = 1 } });
    _ = try link.screen.input(.{ .input = .{ .kind = .pointer_up, .x = x, .y = y } });
    try link.answer();
}

test "typing while answers are on their way loses nothing" {
    var app = try App.init(t.allocator, 10);
    defer app.deinit(t.allocator);
    const link = try Link.create(&app, App.build);
    defer link.destroy();
    try press(link, .textbox, "Name");
    var held: [4][]u8 = undefined;
    for (&held, [_][]const u8{ "a", "b", "c", "d" }) |*bytes, c| {
        _ = try link.screen.input(.{ .text = .{ .value = c } });
        try link.screen.flush(&link.viewer_bytes);
        bytes.* = try link.viewer_bytes.toOwnedSlice(t.allocator);
    }
    // The app answers them one at a time, and each answer arrives at once.
    for (held) |bytes| {
        defer t.allocator.free(bytes);
        const f = wire.decodeFrame(bytes).?;
        try link.session.receive(f.header, f.payload);
        try link.deliver();
        try t.expectEqualStrings("abcd", typed(link));
    }
    try t.expectEqualStrings("abcd", app.name.get());
}

test "a hint that goes away does not take typing with it" {
    var app: Hint = .{};
    const link = try Link.create(&app, Hint.build);
    defer link.destroy();
    try press(link, .textbox, "Name");
    var held: [4][]u8 = undefined;
    for (&held, [_][]const u8{ "a", "b", "c", "d" }) |*bytes, c| {
        _ = try link.screen.input(.{ .text = .{ .value = c } });
        try link.screen.flush(&link.viewer_bytes);
        bytes.* = try link.viewer_bytes.toOwnedSlice(t.allocator);
    }
    for (held) |bytes| {
        defer t.allocator.free(bytes);
        const f = wire.decodeFrame(bytes).?;
        try link.session.receive(f.header, f.payload);
        try link.deliver();
        try t.expectEqualStrings("abcd", typed(link));
    }
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try same(arena.allocator(), &link.host.frame.?, try link.screen.snapshot(), &link.screen);
}

test "what the app does not take, the viewer does not keep" {
    var app: Digits = .{};
    const link = try Link.create(&app, Digits.build);
    defer link.destroy();
    try press(link, .textbox, "Number");
    for ([_][]const u8{ "1", "x", "2" }) |c| {
        _ = try link.screen.input(.{ .text = .{ .value = c } });
        try link.answer();
    }
    try t.expectEqualStrings("12", app.text[0..app.len]);
    try t.expectEqualStrings("12", typed(link));
}

// ── Any change ─────────────────────────────────────────────────────

/// An app that shows whatever the random numbers say: elements that come,
/// go, move and change, with and without keys, in layers and beside others.
const Random = struct {
    seed: u64 = 0,
    random: std.Random.DefaultPrng = .init(0),
    /// Keys from a small set, in any order: the same ones often come back, in
    /// another place. Each is used once in a frame.
    keys: [96]u32 = undefined,
    used: usize = 0,

    fn build(ctx: *anyopaque, ui: *ui_mod.Ui) void {
        const self: *Random = @ptrCast(@alignCast(ctx));
        self.random = .init(self.seed);
        for (&self.keys, 0..) |*k, i| k.* = @intCast(i);
        self.random.random().shuffle(u32, &self.keys);
        self.used = 0;
        self.fill(ui, 0);
    }

    fn fill(self: *Random, ui: *ui_mod.Ui, depth: u32) void {
        const r = self.random.random();
        const count = r.uintLessThan(u32, if (depth == 0) 7 else 4);
        for (0..count) |_| {
            var key: ?u32 = null;
            if (r.boolean() and self.used < self.keys.len) {
                key = self.keys[self.used];
                self.used += 1;
            }
            const kind: types.NodeType = ([_]types.NodeType{ .box, .box, .text, .input, .scroll, .separator })[r.uintLessThan(usize, 6)];
            const node = ui.begin(key, kind, .{});
            defer ui.end();
            switch (kind) {
                .text => node.props.content = ([_][]const u8{ "a", "bb", "a longer line of text", "" })[r.uintLessThan(usize, 4)],
                .input => node.props.value = ([_][]const u8{ "", "x", "yz" })[r.uintLessThan(usize, 3)],
                else => {},
            }
            if (r.uintLessThan(u8, 4) == 0) node.props.name = "named";
            if (r.uintLessThan(u8, 4) == 0) node.props.description = "described";
            if (r.uintLessThan(u8, 4) == 0) node.props.states = if (r.boolean()) &.{"selected"} else &.{};
            if (r.uintLessThan(u8, 5) == 0) node.props.interactive = .clickable;
            if (r.uintLessThan(u8, 4) == 0) ui.look(node).padding = .{ .uniform = @floatFromInt(r.uintLessThan(u8, 9)) };
            if (r.uintLessThan(u8, 5) == 0) ui.look(node).direction = .row;
            if (r.uintLessThan(u8, 6) == 0) ui.look(node).background = .{ .literal = "#336699" };
            if (r.uintLessThan(u8, 8) == 0) ui.extra(node).layer = 1 + r.uintLessThan(u8, 3);
            if (r.uintLessThan(u8, 8) == 0) ui.extra(node).place = .{ .side = .below, .gap = 2 };
            if (r.uintLessThan(u8, 10) == 0) ui.extra(node).collection = .{ .row = 1 + r.uintLessThan(u32, 4) };
            if (r.uintLessThan(u8, 8) == 0) {
                var path = ui.outline();
                path.svg(([_][]const u8{ "M2 2L22 22", "M4 12C4 4 20 4 20 12Z" })[r.uintLessThan(usize, 2)]);
                ui.shape(node, &path, .{ 24, 24 });
            }
            // A reference to an element without a key.
            if (r.uintLessThan(u8, 10) == 0) {
                const other = ui.add(null, .box, .{ .width = .{ .number = 30 } });
                ui.extra(node).source = other.id;
            }
            if (kind == .box or kind == .scroll) if (depth < 3) self.fill(ui, depth + 1);
        }
    }
};

/// The viewer's tree against the app's, element by element. `arrange` has
/// taken both apart the same way, so this is what each of them lays out.
fn sameElements(a: *const types.RenderNode, b: *const types.RenderNode) !void {
    try t.expectEqual(a.node_type, b.node_type);
    if (a.id < UNKEYED) try t.expectEqual(a.id, b.id) else try t.expect(b.id >= UNKEYED);
    var props = a.props;
    inline for (remote.clearable) |name| if (@field(props, name)) |v| {
        if (v.len == 0) @field(props, name) = null;
    };
    try t.expectEqualDeep(props, b.props);
    try t.expectEqualDeep(a.look.*, b.look.*);
    var x = a.extra.*;
    var y = b.extra.*;
    x.source = null;
    y.source = null;
    try t.expectEqualDeep(x, y);
    try t.expectEqualDeep(a.computed_layout, b.computed_layout);
    try t.expectEqual(a.children.items.len, b.children.items.len);
    for (a.children.items, b.children.items) |c, d| try sameElements(c, d);
}

test "patches from any tree to any other give what building it new gives" {
    var app: Random = .{};
    const link = try Link.create(&app, Random.build);
    defer link.destroy();
    var patches: usize = 0;
    var trees: usize = 0;
    var rng = std.Random.DefaultPrng.init(7);
    for (0..1500) |i| {
        errdefer std.debug.print("step {d}, seed {d}\n", .{ i, app.seed });
        // Often a near relative of the last one, sometimes a stranger.
        app.seed = rng.random().uintLessThan(u64, if (i % 3 == 0) 1 << 32 else 16);
        try link.session.step(.none, null);
        if (link.session.sender.sent_tree) trees += 1 else if (link.session.sender.ops > 0) patches += 1;
        try link.deliver();
        const mine = &link.host.frame.?;
        const theirs = &link.screen.frame.?;
        try t.expectEqual(mine.layers.items.len, theirs.layers.items.len);
        for (mine.layers.items, theirs.layers.items) |m, n| try sameElements(m.root, n.root);
    }
    try t.expect(patches > 1000);
    try t.expectEqual(@as(usize, 0), trees);
}

// ── A new connection, and a hostile one ────────────────────────────

test "a viewer that connects again gets everything again" {
    var app = try App.init(t.allocator, 100);
    defer app.deinit(t.allocator);
    const link = try Link.create(&app, App.build);
    defer link.destroy();
    app.count = 3;
    try link.session.step(.none, null);
    try link.deliver();

    link.screen.deinit();
    link.screen = try Screen.init(t.allocator, 800, 600);
    // Half a press was in the air.
    link.session.buttons = 1;
    try link.session.start();
    try link.deliver();
    try t.expect(link.session.sender.sent_tree);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try same(arena.allocator(), &link.host.frame.?, try link.screen.snapshot(), &link.screen);
    const x, const y = .{ 30, 58 };
    _ = try link.screen.input(.{ .input = .{ .kind = .pointer_down, .x = x, .y = y, .buttons = 1 } });
    _ = try link.screen.input(.{ .input = .{ .kind = .pointer_up, .x = x, .y = y } });
    try link.answer();
    try t.expectEqual(@as(u32, 4), app.count);
}

fn header(kind: types.MessageType, len: usize) types.FrameHeader {
    return .{ .magic = types.MAGIC, .version = types.PROTOCOL_VERSION, .msg_type = kind, .length = @intCast(len) };
}

test "what does not fit is an error, not a crash" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const box: types.VNode = .{ .id = 1, .node_type = .box, .props = .{}, .children = &.{} };
    var twice = [_]types.VNode{ .{ .id = 2, .node_type = .box, .props = .{}, .children = &.{} }, .{ .id = 2, .node_type = .box, .props = .{}, .children = &.{} } };
    const cases = [_]struct { msg: encoding.WireMessage, err: anyerror }{
        .{ .msg = .{ .tree = .{ .root = .{ .id = 1, .node_type = .box, .props = .{}, .children = &twice } } }, .err = error.DuplicateNodeId },
        .{ .msg = .{ .tree = .{ .root = .{ .id = 1, .node_type = .box, .props = .{ .width = .{ .number = std.math.nan(f32) } }, .children = &.{} } } }, .err = error.BadValue },
        .{ .msg = .{ .tree = .{ .root = .{ .id = 1, .node_type = .box, .props = .{ .extent = .{ .height = 1e30 } }, .children = &.{} } } }, .err = error.BadValue },
        .{ .msg = .{ .patch = .{ .ops = @constCast(&[_]types.PatchOp{.{ .target = 9, .remove = true }}) } }, .err = error.BadPatch },
        .{ .msg = .{ .patch = .{ .ops = @constCast(&[_]types.PatchOp{.{ .target = 1, .children_insert = .{ .index = 0, .node = box } }}) } }, .err = error.DuplicateNodeId },
        .{ .msg = .{ .patch = .{ .ops = @constCast(&[_]types.PatchOp{.{ .target = 1, .set = .{ .gap = std.math.inf(f32) } }}) } }, .err = error.BadValue },
    };
    for (cases) |case| {
        var screen = try Screen.init(t.allocator, 100, 100);
        defer screen.deinit();
        var encoder: encoding.Encoder = .init(t.allocator);
        defer encoder.deinit();
        const first = try encoder.encode(a, .{ .tree = .{ .root = box } });
        try screen.apply(header(.tree, first.len), first);
        const bytes = try encoder.encode(a, case.msg);
        try t.expectError(case.err, screen.apply(header(case.msg.messageType(), bytes.len), bytes));
    }

    // Patch after patch cannot nest elements without end.
    var screen = try Screen.init(t.allocator, 100, 100);
    defer screen.deinit();
    var encoder: encoding.Encoder = .init(t.allocator);
    defer encoder.deinit();
    const first = try encoder.encode(a, .{ .tree = .{ .root = box } });
    try screen.apply(header(.tree, first.len), first);
    var deepest: u32 = 1;
    const refused = while (deepest < 400) : (deepest += 1) {
        const child: types.VNode = .{ .id = deepest + 1, .node_type = .box, .props = .{}, .children = &.{} };
        const bytes = try encoder.encode(a, .{ .patch = .{ .ops = @constCast(&[_]types.PatchOp{.{ .target = deepest, .children_insert = .{ .index = 0, .node = child } }}) } });
        screen.apply(header(.patch, bytes.len), bytes) catch |err| break err;
    } else return error.NotRefused;
    try t.expectEqual(error.TooDeep, refused);
    try t.expectEqual(@as(u32, encoding.max_tree_depth), deepest);

    // The app takes only what a viewer may send, and values of the right shape.
    var app = try App.init(t.allocator, 10);
    defer app.deinit(t.allocator);
    const link = try Link.create(&app, App.build);
    defer link.destroy();
    const tree = try encoder.encode(a, .{ .tree = .{ .root = box } });
    try t.expectError(error.Unexpected, link.session.receive(header(.tree, tree.len), tree));
    for ([_]encoding.WireMessage{
        .{ .update = .{ .updates = &.{.{ .slot = remote.cells.pointer, .value = .{ .number = 1 }, .seq = 1 }} } },
        .{ .env = .{ .env_info = .{ .display_width = 1 << 30 } } },
    }) |msg| {
        const bytes = try encoder.encode(a, msg);
        try t.expectError(error.BadValue, link.session.receive(header(msg.messageType(), bytes.len), bytes));
    }
    const many = [_]types.CellUpdateWire{.{ .slot = 4000, .value = .{ .number = 1 }, .seq = 1 }} ** 65;
    const bytes = try encoder.encode(a, .{ .update = .{ .updates = &many } });
    try t.expectError(error.TooLarge, link.session.receive(header(.update, bytes.len), bytes));
}

test "damaged messages are refused or drawn, never fatal" {
    var app = try App.init(t.allocator, 100);
    defer app.deinit(t.allocator);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Real messages of both directions, to damage.
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var session: remote.Session = .init(t.allocator, &host, .{ .width = 800, .height = 600 }, &app, App.build);
    defer session.deinit();
    var viewer = try Screen.init(t.allocator, 800, 600);
    defer viewer.deinit();
    var from_app: std.ArrayList(u8) = .empty;
    var from_viewer: std.ArrayList(u8) = .empty;
    defer from_viewer.deinit(t.allocator);
    try session.start();
    try from_app.appendSlice(a, session.out.items);
    var left: []const u8 = session.out.items;
    while (wire.decodeFrame(left)) |f| {
        try viewer.apply(f.header, f.payload);
        left = left[wire.HEADER_SIZE + f.payload.len ..];
    }
    session.out.clearRetainingCapacity();
    app.dialog = true;
    try session.step(.none, null);
    try from_app.appendSlice(a, session.out.items);
    session.out.clearRetainingCapacity();
    try viewer.environment(&from_viewer);
    _ = try viewer.input(.{ .input = .{ .kind = .pointer_down, .x = 30, .y = 58, .buttons = 1 } });
    _ = try viewer.input(.{ .input = .{ .kind = .key, .key_name = "Tab" } });
    try viewer.flush(&from_viewer);

    var rng = std.Random.DefaultPrng.init(11);
    const r = rng.random();
    var refused: usize = 0;
    var taken: usize = 0;
    for (0..1500) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        var screen = try Screen.init(t.allocator, 800, 600);
        defer screen.deinit();
        const to_viewer = round % 3 != 0;
        var rest: []const u8 = if (to_viewer) from_app.items else from_viewer.items;
        const count = blk: {
            var n: usize = 0;
            var copy = rest;
            while (wire.decodeFrame(copy)) |f| : (n += 1) copy = copy[wire.HEADER_SIZE + f.payload.len ..];
            break :blk n;
        };
        const victim = r.uintLessThan(usize, count);
        var i: usize = 0;
        while (wire.decodeFrame(rest)) |f| : (i += 1) {
            rest = rest[wire.HEADER_SIZE + f.payload.len ..];
            var bytes = try t.allocator.dupe(u8, f.payload);
            defer t.allocator.free(bytes);
            var head = f.header;
            if (i == victim and bytes.len > 0) {
                switch (r.uintLessThan(u8, 4)) {
                    0 => for (0..1 + r.uintLessThan(usize, 4)) |_| {
                        bytes[r.uintLessThan(usize, bytes.len)] = r.int(u8);
                    },
                    1 => bytes = try t.allocator.realloc(bytes, r.uintLessThan(usize, bytes.len)),
                    2 => r.bytes(bytes),
                    else => head.msg_type = ([_]types.MessageType{ .tree, .patch, .define, .subscribe, .update, .env, .data, .schema, .error_msg })[r.uintLessThan(usize, 9)],
                }
            }
            const result = if (to_viewer) screen.apply(head, bytes) else session.receive(head, bytes);
            if (result) |_| {
                if (i == victim) taken += 1;
            } else |_| {
                refused += 1;
                break;
            }
        }
        if (to_viewer) {
            if (screen.frame != null) {
                _ = try screen.snapshot();
                _ = try screen.drawList(1);
            }
        } else session.out.clearRetainingCapacity();
    }
    try t.expect(refused > 200 and taken > 0);
}

test "two viewers of one app share its data, and each has its own place in it" {
    var app = try App.init(t.allocator, 1000);
    defer app.deinit(t.allocator);
    const one = try Link.create(&app, App.build);
    defer one.destroy();
    const two = try Link.create(&app, App.build);
    defer two.destroy();
    _ = try one.screen.input(.{ .input = .{ .kind = .pointer_move, .x = 100, .y = 400 } });
    try one.screen.scroll(0, 640);
    try one.answer();
    try press(one, .button, "Add");
    // The app says that its data has changed.
    try two.session.step(.none, null);
    try two.deliver();
    const nodes = (try two.screen.snapshot()).nodes;
    try t.expect(!semantics.find(nodes, .button, "Reset").?.disabled);
    try t.expectEqual([2]f32{ 0, 0 }, place(&two.screen));
    try t.expectEqual([2]f32{ 640, 640 }, place(&one.screen));
}

test "the viewer says what the main modifier is" {
    const M = types.Modifiers;
    const Saver = struct {
        saved: u32 = 0,

        fn build(ctx: *anyopaque, ui: *ui_mod.Ui) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (widgets.button(ui, "save", .{ .label = "Save", .action = "file.save", .shortcut = "mod+s" })) self.saved += 1;
        }

        fn press(link: *Link, modifiers: u32) !void {
            _ = try link.screen.input(.{ .input = .{ .kind = .key, .key_name = "s", .phase = .press, .modifiers = modifiers } });
            try link.answer();
        }

        fn hint(link: *Link) ![]const u8 {
            return semantics.find((try link.screen.snapshot()).nodes, .button, "Save").?.description.?;
        }
    };
    var app: Saver = .{};
    const link = try Link.create(&app, Saver.build);
    defer link.destroy();
    try Saver.press(link, M.control);
    try t.expectEqual(1, app.saved);
    try t.expectEqualStrings("Ctrl+S", try Saver.hint(link));
    try link.screen.setMain(.command);
    try link.answer();
    try t.expectEqualStrings("Cmd+S", try Saver.hint(link));
    try Saver.press(link, M.control);
    try Saver.press(link, M.meta);
    try t.expectEqual(2, app.saved);
}

test "a viewer with other fonts: the app lays out like it, and a press is for what the user saw" {
    const Page = struct {
        pressed: u32 = 0,

        fn build(ctx: *anyopaque, ui: *ui_mod.Ui) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            for (0..20) |_| _ = widgets.text(ui, "Some words that are about as long as a line can be here");
            for (0..5) |i| if (widgets.button(ui, i, .{ .label = std.fmt.allocPrint(ui.arena, "B{d}", .{i}) catch "" })) {
                self.pressed = @intCast(i);
            };
        }

        fn press(link: *Link) !void {
            const at = semantics.find((try link.screen.snapshot()).nodes, .button, "B3").?.bounds;
            for ([_]types.InputKind{ .pointer_move, .pointer_down, .pointer_up }) |kind| {
                _ = try link.screen.input(.{ .input = .{ .kind = kind, .x = at.x + 2, .y = at.y + 2, .buttons = if (kind == .pointer_down) 1 else 0, .click_count = 1 } });
                try link.answer();
            }
        }
    };
    const Widths = @import("../viewer/widths.zig").Widths;
    var app: Page = .{};
    const link = try Link.create(&app, Page.build);
    defer link.destroy();
    var canonical = @import("../viewer/text_stack.zig").canonical();
    var wide = Widths.of(&canonical);
    wide.line *= 1.5;
    for (&wide.normal) |*n| n.* *= 1.25;
    const stack = wide.asTextStack();
    link.screen.stack = &stack;
    try link.screen.show();
    try link.answer();
    const seen = semantics.find((try link.screen.snapshot()).nodes, .button, "B3").?.bounds;
    const laid = semantics.find((try link.host.frame.?.snapshot()).nodes, .button, "B3").?.bounds;
    try t.expectApproxEqAbs(seen.y, laid.y, 1);
    try t.expectApproxEqAbs(seen.width, laid.width, 1);
    try Page.press(link);
    try t.expectEqual(3, app.pressed);

    // One that does not say how it measures.
    app.pressed = 0;
    link.session.view.stack = null;
    try link.session.step(.none, null);
    try link.deliver();
    const other = semantics.find((try link.host.frame.?.snapshot()).nodes, .button, "B3").?.bounds;
    try t.expect(@abs(other.y - seen.y) > 32);
    try Page.press(link);
    try t.expectEqual(3, app.pressed);
}
