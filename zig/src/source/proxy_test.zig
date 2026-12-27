//! Apps inside another app, and one app for several viewers.
const std = @import("std");
const t = std.testing;
const types = @import("../core/types.zig");
const wire = @import("../core/wire.zig");
const encoding = @import("../core/encoding.zig");
const interaction = @import("../viewer/interaction.zig");
const semantics = @import("../viewer/semantics.zig");
const Screen = @import("../viewer/remote.zig").Screen;
const remote = @import("remote.zig");
const proxy_mod = @import("proxy.zig");
const Proxy = proxy_mod.Proxy;
const Source = proxy_mod.Source;
const remote_app = @import("remote_app.zig");
const same = @import("remote_test.zig").same;
const ui_mod = @import("ui.zig");
const w = @import("widgets.zig");
const App = remote_app.App;
const Host = ui_mod.Host;

const ROWS = 5000;

/// One app with its session, and the proxy's end of the connection.
const Far = struct {
    app: App,
    host: Host,
    session: remote.Session,
    source: Source,
    /// Hold back what the app says, as a slow network does.
    slow: bool = false,

    fn create() !*Far {
        const self = try t.allocator.create(Far);
        self.* = .{ .app = try App.init(t.allocator, ROWS), .host = try .init(t.allocator), .session = undefined, .source = try .init(t.allocator) };
        self.session = .init(t.allocator, &self.host, .{ .width = 300, .height = 200 }, &self.app, App.build);
        try self.session.start();
        return self;
    }

    fn destroy(self: *Far) void {
        self.source.deinit();
        self.session.deinit();
        self.host.deinit();
        self.app.deinit(t.allocator);
        t.allocator.destroy(self);
    }

    /// Both ways. True if anything went.
    fn carry(self: *Far) !bool {
        var any = false;
        if (self.source.out.items.len > 0) {
            any = true;
            try frames(&self.source.out, &self.session, remote.Session.receive);
        }
        if (self.session.out.items.len > 0 and !self.slow and !self.source.lost) {
            any = true;
            try frames(&self.session.out, &self.source, Source.receive);
        }
        return any;
    }
};

fn frames(from: *std.ArrayList(u8), to: anytype, take: anytype) !void {
    const bytes = try t.allocator.dupe(u8, from.items);
    defer t.allocator.free(bytes);
    from.clearRetainingCapacity();
    var left: []const u8 = bytes;
    while (left.len > 0) {
        const f = wire.decodeFrame(left) orelse return error.BadFrame;
        try take(to, f.header, f.payload);
        left = left[wire.HEADER_SIZE + f.payload.len ..];
    }
}

/// A person with a window.
const Desk = struct {
    room: *Room,
    proxy: *Proxy,
    screen: Screen,
    up: std.ArrayList(u8) = .empty,
    split: f32 = 50,
    watch: bool = false,
    bar: bool = true,
    palette: bool = false,
    query: []const u8 = "",
    filter: bool = false,
    opened: bool = false,
    messages: usize = 0,

    fn create(room: *Room, width: u32, height: u32, view_only: bool) !*Desk {
        const self = try t.allocator.create(Desk);
        self.* = .{ .room = room, .proxy = try Proxy.create(t.allocator, .{ .width = 800, .height = 600 }, self, build), .screen = try Screen.init(t.allocator, width, height) };
        self.proxy.session.view_only = view_only;
        return self;
    }

    fn open(self: *Desk) !void {
        self.opened = true;
        try self.proxy.start();
        try self.deliver();
        try self.screen.environment(&self.up);
        try self.room.settle();
    }

    fn destroy(self: *Desk) void {
        self.proxy.destroy();
        self.screen.deinit();
        self.up.deinit(t.allocator);
        t.allocator.destroy(self);
    }

    fn deliver(self: *Desk) !void {
        try frames(&self.proxy.session.out, &self.screen, Screen.apply);
    }

    fn hides(_: *anyopaque, node: *types.RenderNode) bool {
        if (node.props.content) |c| if (std.mem.startsWith(u8, c, "Hello")) return false;
        return true;
    }

    fn build(ctx: *anyopaque, ui: *ui_mod.Ui) void {
        const self: *Desk = @ptrCast(@alignCast(ctx));
        if (self.bar) {
            _ = w.row(ui, 8);
            if (w.button(ui, "palette", .{ .label = "Palette" })) self.palette = true;
            ui.end();
        }
        const body = ui.begin("body", .box, .{ .direction = .row, .flex = 1, .@"align" = .stretch });
        defer ui.end();
        const mode: proxy_mod.Mount = .{ .watch = self.watch, .filter = if (self.filter) .{ .ctx = self, .call = hides } else null };
        for (self.room.apps.items, 0..) |far, i| {
            if (i == 1) if (w.splitter(ui, "split", .{ .name = "Split", .percent = self.split })) |p| {
                self.split = p;
            };
            const node = self.proxy.mount(ui, i, &far.source, mode);
            node.props.name = if (i == 0) "left" else "right";
            if (self.room.apps.items.len > 1) ui.look(node).flex = if (i == 0) self.split else 100 - self.split;
        }
        if (ui.shortcut("Mod+K")) self.palette = true;
        if (self.palette) {
            const d = w.dialog(ui, "palette box", "Commands", 200);
            _ = w.field(ui, "query", .{ .name = "Command", .value = self.query });
            ui.end();
            if (ui.dismissed(d)) self.palette = false;
        }
        _ = body;
    }

    fn act(self: *Desk, event: interaction.Event) !void {
        _ = try self.screen.input(event);
        try self.screen.flush(&self.up);
        try self.room.settle();
    }

    fn pointer(self: *Desk, kind: types.InputKind, p: [2]f32) !void {
        try self.act(.{ .input = .{ .kind = kind, .x = p[0], .y = p[1], .buttons = if (kind == .pointer_down) 1 else 0 } });
    }

    fn press(self: *Desk, p: [2]f32) !void {
        try self.pointer(.pointer_move, p);
        try self.pointer(.pointer_down, p);
        try self.pointer(.pointer_up, p);
    }

    fn key(self: *Desk, name: []const u8, modifiers: u32) !void {
        try self.act(.{ .input = .{ .kind = .key, .key_name = name, .modifiers = modifiers } });
    }

    fn write(self: *Desk, text: []const u8) !void {
        try self.act(.{ .text = .{ .value = text } });
    }

    /// The element with this role and name in app `i`, or in the shell.
    fn item(self: *Desk, i: ?usize, role: types.Role, name: []const u8) !?semantics.Item {
        const shown = try self.screen.snapshot();
        const area = if (i) |n| (semantics.find(shown.nodes, .group, if (n == 0) "left" else "right") orelse return null).bounds else null;
        for (shown.nodes) |it| {
            if (it.role != role or !std.mem.eql(u8, it.name, name)) continue;
            const x = it.bounds.x + it.bounds.width / 2;
            const y = it.bounds.y + it.bounds.height / 2;
            if (area) |r| if (x < r.x or y < r.y or x >= r.x + r.width or y >= r.y + r.height) continue;
            return it;
        }
        return null;
    }

    fn where(self: *Desk, i: ?usize, role: types.Role, name: []const u8) ![2]f32 {
        const it = try self.item(i, role, name) orelse return error.NotFound;
        return .{ it.bounds.x + it.bounds.width / 2, it.bounds.y + it.bounds.height / 2 };
    }

    fn click(self: *Desk, i: ?usize, role: types.Role, name: []const u8) !void {
        try self.press(try self.where(i, role, name));
    }

    fn shows(self: *Desk, text: []const u8) bool {
        var it = self.screen.frame.?.tree.node_index.valueIterator();
        while (it.next()) |n| if (n.*.props.content) |c| if (std.mem.eql(u8, c, text)) return true;
        return false;
    }

    /// The name of what has the focus.
    fn focus(self: *Desk) !?[]const u8 {
        const shown = try self.screen.snapshot();
        for (shown.nodes) |it| if (it.id == shown.focus) return it.name;
        return null;
    }
};

const Room = struct {
    apps: std.ArrayList(*Far) = .empty,
    desks: std.ArrayList(*Desk) = .empty,
    /// Compare after each step.
    strict: bool = true,

    fn init(count: usize) !*Room {
        const self = try t.allocator.create(Room);
        self.* = .{};
        for (0..count) |_| try self.apps.append(t.allocator, try Far.create());
        return self;
    }

    fn desk(self: *Room, width: u32, height: u32, view_only: bool) !*Desk {
        const d = try Desk.create(self, width, height, view_only);
        try self.desks.append(t.allocator, d);
        return d;
    }

    fn deinit(self: *Room) void {
        for (self.desks.items) |d| d.destroy();
        for (self.apps.items) |a| a.destroy();
        self.desks.deinit(t.allocator);
        self.apps.deinit(t.allocator);
        t.allocator.destroy(self);
    }

    /// Carry messages until nobody has anything to say.
    fn settle(self: *Room) !void {
        for (0..20) |_| {
            var any = false;
            for (self.desks.items) |d| if (d.opened and d.up.items.len > 0) {
                any = true;
                try frames(&d.up, d.proxy, Proxy.receive);
            };
            for (self.apps.items) |a| any = try a.carry() or any;
            for (self.desks.items) |d| {
                if (!d.opened) continue;
                try d.proxy.refresh();
                if (d.proxy.session.out.items.len == 0) continue;
                any = true;
                try d.deliver();
            }
            if (!any) break;
        } else return error.NeverSettles;
        if (self.strict) for (self.desks.items) |d| {
            if (!d.opened) continue;
            try d.screen.show();
            if (!d.proxy.session.view_only) try shellAgrees(d);
        };
    }
};

/// The viewer shows what the proxy built.
fn shellAgrees(d: *Desk) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try same(arena.allocator(), &d.proxy.host.frame.?, try d.screen.snapshot(), &d.screen);
}

test "an app that fills a proxy looks as it does without one" {
    const room = try Room.init(1);
    defer room.deinit();
    const d = try room.desk(700, 500, false);
    d.bar = false;
    try d.open();
    const far = room.apps.items[0];
    const names = [_][]const u8{ "Add", "Settings" };
    for (0..3) |step| {
        if (step > 0) try d.click(0, .button, names[step - 1]);
        // The app's own frame, at the size it was told, with nothing hovered.
        try d.pointer(.pointer_move, .{ 699, 499 });
        try t.expectEqual(@as(f32, 700), far.host.frame.?.size.width);
        const x = try far.host.frame.?.drawList(1);
        const y = try d.screen.drawList(1);
        try t.expectEqual(x.glyph_count, y.glyph_count);
        try t.expectEqual(x.rect_count, y.rect_count);
        for (x.glyphs[0..x.glyph_count], y.glyphs[0..y.glyph_count]) |g, h| {
            try t.expectEqualSlices(u8, std.mem.asBytes(&g.rect), std.mem.asBytes(&h.rect));
            try t.expectEqualSlices(u8, std.mem.asBytes(&g.color), std.mem.asBytes(&h.color));
        }
        for (x.rects[0..x.rect_count], y.rects[0..y.rect_count]) |r, q| {
            // Cut off at the edge of the window, where the app has no edge.
            var cut = q;
            cut.clip = r.clip;
            try t.expectEqualSlices(u8, std.mem.asBytes(&r), std.mem.asBytes(&cut));
        }
    }
    try t.expect(far.app.dialog);
}

test "two apps side by side, each with its own input" {
    const room = try Room.init(2);
    defer room.deinit();
    const d = try room.desk(1000, 600, false);
    try d.open();
    const a = &room.apps.items[0].app;
    const b = &room.apps.items[1].app;
    try d.click(0, .button, "Add");
    try d.click(1, .button, "Add");
    try d.click(1, .button, "Add");
    try t.expectEqual(1, a.count);
    try t.expectEqual(2, b.count);

    // Each has the size of its part, and gets a new one with the splitter.
    const half = room.apps.items[0].host.frame.?.size.width;
    try t.expect(half > 480 and half < 500);
    const grip = try d.where(null, .separator, "Split");
    try d.pointer(.pointer_move, grip);
    try d.pointer(.pointer_down, grip);
    try d.act(.{ .input = .{ .kind = .pointer_move, .x = grip[0] - 200, .y = grip[1], .buttons = 1 } });
    try d.pointer(.pointer_up, .{ grip[0] - 200, grip[1] });
    try t.expect(@abs(room.apps.items[0].host.frame.?.size.width - (half - 200)) < 3);
    try t.expectEqual(1, a.count);

    // Text, in fields of the same name.
    try d.click(0, .textbox, "Name");
    for ([_][]const u8{ "A", "d", "a" }) |c| try d.write(c);
    try d.click(1, .textbox, "Name");
    try t.expectEqual(null, room.apps.items[0].host.viewer.core.focus_node);
    try d.write("Bob");
    try d.key("Backspace", 0);
    try t.expectEqualStrings("Ada", a.name.get());
    try t.expectEqualStrings("Bo", b.name.get());

    // Tab goes from one to the next, and each app hears of it.
    try d.click(0, .checkbox, "Verbose");
    var steps: usize = 0;
    while (room.apps.items[0].host.viewer.core.focus_node != null) : (steps += 1) {
        try t.expect(steps < 10);
        try d.key("Tab", 0);
    }
    try t.expectEqualStrings("Split", (try d.focus()).?);
    try d.key("Tab", 0);
    try t.expectEqualStrings("Add", (try d.focus()).?);
    try d.key("Enter", 0);
    try t.expectEqual(3, b.count);
    try t.expectEqual(1, a.count);
    try d.key("Tab", types.Modifiers.shift);
    try t.expectEqual(null, room.apps.items[1].host.viewer.core.focus_node);

    // A press that began in one stays there.
    const add = try d.where(0, .button, "Add");
    const other = try d.where(1, .button, "Add");
    try d.pointer(.pointer_down, add);
    try d.act(.{ .input = .{ .kind = .pointer_move, .x = other[0], .y = other[1], .buttons = 1 } });
    try d.pointer(.pointer_up, other);
    try t.expectEqual(1, a.count);
    try t.expectEqual(3, b.count);
}

test "a dialog holds up only the app that it is in" {
    const room = try Room.init(2);
    defer room.deinit();
    const d = try room.desk(1000, 600, false);
    try d.open();
    const a = &room.apps.items[0].app;
    const b = &room.apps.items[1].app;
    try d.click(0, .button, "Settings");
    try t.expect(a.dialog);
    try t.expectEqualStrings("Title", (try d.focus()).?);
    const left = (try d.item(null, .group, "left")).?.bounds;
    const box = (try d.item(0, .dialog, "Settings")).?.bounds;
    // In the middle of its own part.
    try t.expect(@abs(box.x + box.width / 2 - left.x - left.width / 2) < 2);
    // Behind it nothing works, and beside it everything.
    const under = try d.where(0, .button, "Add");
    try d.click(1, .button, "Add");
    try t.expectEqual(1, b.count);
    try t.expect(a.dialog);
    try d.press(under);
    try t.expectEqual(0, a.count);
    // That press was away from it, so it closed.
    try t.expect(!a.dialog);
    try d.click(0, .button, "Settings");
    try d.write("Walls");
    try d.key("Escape", 0);
    try t.expect(!a.dialog);
    try t.expectEqualStrings("Walls", a.title.get());

    // The shell's own shortcut and dialog are over both, and take the focus
    // from the app and give it back.
    try d.click(1, .textbox, "Name");
    try d.key("k", types.Modifiers.control);
    try t.expect(d.palette);
    try t.expectEqualStrings("Command", (try d.focus()).?);
    try t.expectEqual(null, room.apps.items[1].host.viewer.core.focus_node);
    try d.press(try d.where(0, .button, "Settings"));
    try t.expect(!a.dialog);
    try t.expect(!d.palette);
}

test "scrolling waits for the app and not for the proxy" {
    const room = try Room.init(2);
    defer room.deinit();
    const d = try room.desk(1000, 600, false);
    try d.open();
    const far = room.apps.items[0];
    try t.expect(d.screen.answers);
    try d.pointer(.pointer_move, try d.where(0, .gridcell, "Part 2"));
    far.slow = true;
    room.strict = false;
    try d.screen.scroll(0, 64);
    try d.screen.flush(&d.up);
    try room.settle();
    // The proxy has it, and the app has not answered: the guess stays.
    try t.expectEqual(@as(usize, 1), d.proxy.waiting.items.len);
    const before = try d.where(0, .gridcell, "Part 5");
    // The other app goes on meanwhile.
    try d.click(1, .button, "Add");
    try t.expectEqual(1, room.apps.items[1].app.count);
    try t.expectEqual(before, try d.where(0, .gridcell, "Part 5"));
    var asked = d.screen.asked.valueIterator();
    try t.expect(!asked.next().?.over);
    far.slow = false;
    try room.settle();
    asked = d.screen.asked.valueIterator();
    try t.expect(asked.next().?.over);
    try t.expectEqual(before, try d.where(0, .gridcell, "Part 5"));
    try t.expectEqual(@as(usize, 0), d.proxy.waiting.items.len);
    // One that never answers again holds nobody up once it is gone.
    far.slow = true;
    try d.pointer(.pointer_move, before);
    try d.screen.scroll(0, 64);
    try d.screen.flush(&d.up);
    try room.settle();
    try t.expectEqual(@as(usize, 1), d.proxy.waiting.items.len);
    far.source.close();
    try room.settle();
    try t.expectEqual(@as(usize, 0), d.proxy.waiting.items.len);
}

test "an app that breaks the rules or goes away leaves the other one alone" {
    const room = try Room.init(2);
    defer room.deinit();
    const d = try room.desk(1000, 600, false);
    try d.open();
    const far = room.apps.items[0];
    try d.click(0, .button, "Add");
    // A patch for something that is not there.
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var encoder: encoding.Encoder = .init(t.allocator);
    defer encoder.deinit();
    encoder.needs_tree = false;
    var ops = [_]types.PatchOp{.{ .target = 999_999, .set = .{ .content = "x" } }};
    const bad = try encoder.encode(arena.allocator(), .{ .patch = .{ .ops = &ops } });
    try t.expectError(error.BadPatch, far.source.receive(wire.decodeHeader(&wire.encodeHeader(.patch, @intCast(bad.len), 1, 1)).?, bad));
    try t.expect(far.source.lost);
    try room.settle();
    // It still shows, and does nothing.
    try t.expect(d.shows("Count: 1"));
    try d.press(try d.where(0, .button, "Add"));
    try t.expectEqual(1, far.app.count);
    try d.click(1, .button, "Add");
    try t.expectEqual(1, room.apps.items[1].app.count);
    // Then the shell drops it.
    _ = room.apps.orderedRemove(0);
    try d.proxy.forget(&far.source);
    try d.proxy.step(.none);
    try room.settle();
    far.destroy();
    try t.expect(!d.shows("Count: 1") or room.apps.items[0].app.count == 1);
    try d.click(0, .button, "Add");
    try t.expectEqual(2, room.apps.items[0].app.count);
}

test "one app, several viewers: one drives and the others look on" {
    const room = try Room.init(1);
    defer room.deinit();
    const d = try room.desk(800, 600, false);
    const guest = try room.desk(500, 400, true);
    const second = try room.desk(900, 700, false);
    try d.open();
    guest.filter = true;
    try guest.open();
    try second.open();
    const app = &room.apps.items[0].app;
    // The size is that of the one who drives.
    try t.expectEqual(@as(f32, 800), room.apps.items[0].host.frame.?.size.width);
    try d.click(0, .textbox, "Name");
    try d.write("Ada");
    try d.click(0, .button, "Add");
    for ([_]*Desk{ d, guest, second }) |x| try t.expect(x.shows("Count: 1"));
    // Left out for the guest, and not only hidden.
    try t.expect(second.shows("Hello, Ada"));
    try t.expect(!guest.shows("Hello, Ada"));

    // Looking on: nothing they do gets through, whatever they send. The forged
    // messages say what their viewers do not show, so stop comparing.
    room.strict = false;
    for ([_]*Desk{ guest, second }) |x| {
        try x.press(try x.where(0, .textbox, "Name"));
        try x.write("zzz");
        try x.key("Tab", 0);
        try x.key("Enter", 0);
        const id = (try x.item(0, .textbox, "Name")).?.id;
        for ([_]u32{ remote.cells.click, remote.cells.text, remote.cells.focus, remote.cells.scroll }) |slot| {
            try x.screen.outbox.writes.append(t.allocator, .{ .slot = slot, .seq = 1, .value = .{ .raw = .{ .fields = try x.screen.outbox.waiting.allocator().dupe(@import("../core/expr.zig").RawField, &.{
                .{ .key = "target", .value = .{ .number = @floatFromInt(id) } }, .{ .key = "text", .value = .{ .string = "forged" } },
                .{ .key = "scrollTop", .value = .{ .number = 500 } },
            }) } } });
        }
        try x.screen.flush(&x.up);
        try room.settle();
        // Enter was on the shell's own button by then.
        x.palette = false;
        try x.proxy.step(.none);
        try room.settle();
    }
    try t.expectEqualStrings("Ada", app.name.get());
    try t.expectEqual(1, app.count);
    try t.expectEqual(null, (try second.item(0, .button, "Add")).?.action);

    // The second one takes it over.
    second.proxy.take(&room.apps.items[0].source);
    try room.settle();
    try t.expect(second.proxy.has(&room.apps.items[0].source));
    try t.expectEqual(@as(f32, 900), room.apps.items[0].host.frame.?.size.width);
    try second.click(0, .button, "Add");
    try d.press(try d.where(0, .button, "Add"));
    try t.expectEqual(2, app.count);
    try t.expect(guest.shows("Count: 2"));
    // The guest cannot.
    guest.proxy.take(&room.apps.items[0].source);
    try t.expect(second.proxy.has(&room.apps.items[0].source));
}

test "a session that is view only shows everything and takes nothing" {
    const Secret = struct {
        clicks: u32 = 0,

        fn build(ctx: *anyopaque, ui: *ui_mod.Ui) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (w.button(ui, "go", .{ .label = "Go" })) self.clicks += 1;
            const f = ui.add("pass", .input, .{ .flags = .{ .secret = true }, .name = "Password" });
            f.props.value = "hünter";
        }
    };
    var data: Secret = .{};
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var session: remote.Session = .init(t.allocator, &host, .{ .width = 300, .height = 200 }, &data, Secret.build);
    defer session.deinit();
    session.view_only = true;
    var screen = try Screen.init(t.allocator, 300, 200);
    defer screen.deinit();
    try session.start();
    try t.expect(std.mem.indexOf(u8, session.out.items, "nter") == null);
    try frames(&session.out, &screen, Screen.apply);
    const go = semantics.find((try screen.snapshot()).nodes, .button, "Go").?.bounds;
    var up: std.ArrayList(u8) = .empty;
    defer up.deinit(t.allocator);
    for ([_]types.InputKind{ .pointer_move, .pointer_down, .pointer_up }) |kind| {
        _ = try screen.input(.{ .input = .{ .kind = kind, .x = go.x + 5, .y = go.y + 5, .buttons = if (kind == .pointer_down) 1 else 0 } });
        try screen.flush(&up);
    }
    try frames(&up, &session, remote.Session.receive);
    try t.expectEqual(0, data.clicks);
    try t.expectEqual(null, host.viewer.core.pressed_node);
}

/// An app that is not made with `Ui`: it writes its own messages.
const Raw = struct {
    source: Source,
    encoder: encoding.Encoder,
    seq: u64 = 0,

    fn init() !Raw {
        return .{ .source = try .init(t.allocator), .encoder = .init(t.allocator) };
    }

    fn deinit(self: *Raw) void {
        self.source.deinit();
        self.encoder.deinit();
    }

    fn say(self: *Raw, msg: encoding.WireMessage) !void {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        const payload = try self.encoder.encode(arena.allocator(), msg);
        self.seq += 1;
        try self.source.receive(wire.decodeHeader(&wire.encodeHeader(msg.messageType(), @intCast(payload.len), 1, self.seq)).?, payload);
    }

    /// The updates that arrived for a cell since the last call.
    fn heard(self: *Raw, slot: u32) !usize {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        var decoder: encoding.Decoder = .{};
        var n: usize = 0;
        var left: []const u8 = self.source.out.items;
        while (wire.decodeFrame(left)) |f| {
            left = left[wire.HEADER_SIZE + f.payload.len ..];
            const m = try decoder.decode(arena.allocator(), f.header.msg_type, f.payload);
            if (m == .update) for (m.update.updates) |u| {
                if (u.slot == slot) n += 1;
            };
        }
        self.source.out.clearRetainingCapacity();
        return n;
    }

    fn ref(args: *[1]expr.CellValue, slot: u32) types.SlotValue {
        args[0] = .{ .number = @floatFromInt(slot) };
        return .{ .cell = .{ .expr = .{ .op = "ref", .args = args } } };
    }
};
const expr = @import("../core/expr.zig");

const Pair = struct {
    proxy: *Proxy = undefined,
    raw: [2]Raw,

    fn build(ctx: *anyopaque, ui: *ui_mod.Ui) void {
        const self: *Pair = @ptrCast(@alignCast(ctx));
        for (&self.raw, 0..) |*r, i| {
            const node = self.proxy.mount(ui, i, &r.source, .{});
            node.props.name = if (i == 0) "left" else "right";
        }
    }
};

test "colors of apps with the same numbers stay apart, also for a new viewer" {
    var pair: Pair = .{ .raw = .{ try .init(), try .init() } };
    defer for (&pair.raw) |*r| r.deinit();
    pair.proxy = try Proxy.create(t.allocator, .{ .width = 400, .height = 300, .time = 0 }, &pair, Pair.build);
    defer pair.proxy.destroy();
    var args: [1]expr.CellValue = undefined;
    for (&pair.raw, [_][]const u8{ "#ff0000", "#0000ff" }) |*r, color| {
        // One color by way of another, whose definition comes later.
        try r.say(.{ .define = .{ .slot = 301, .value = Raw.ref(&args, 300) } });
        try r.say(.{ .define = .{ .slot = 300, .value = .{ .cell = .{ .string = color } } } });
        // And one like that of the standard buttons.
        const button = pair.proxy.host.viewer.core.slots.get(remote_controls).?.*;
        try r.say(.{ .define = .{ .slot = remote_controls, .value = button } });
        try r.say(.{ .tree = .{ .root = .{ .id = 7, .node_type = .box, .props = .{ .background = .{ .slot = 301 }, .border = .{ .width = .{ .uniform = 2 }, .color = .{ .slot = remote_controls } }, .name = "it", .role = .group }, .children = &.{} } } });
    }
    for (0..2) |round| {
        var screen = try Screen.init(t.allocator, 400, 300);
        defer screen.deinit();
        try pair.proxy.start();
        try frames(&pair.proxy.session.out, &screen, Screen.apply);
        if (round == 0) {
            // The shell's own number, because it is the same.
            try t.expectEqual(remote_controls, pair.proxy.known.items[0].slots.get(remote_controls).?);
            try t.expectEqual([2]u32{ 1, 1 }, [2]u32{ try colored(&screen, .{ 1, 0, 0 }), try colored(&screen, .{ 0, 0, 1 }) });
            // A change of one app's color.
            try pair.raw[1].say(.{ .define = .{ .slot = 300, .value = .{ .cell = .{ .string = "#00ff00" } } } });
            // And of its buttons, which are now different ones.
            try pair.raw[1].say(.{ .define = .{ .slot = remote_controls, .value = .{ .cell = .{ .string = "#ffffff" } } } });
            try pair.proxy.refresh();
            try frames(&pair.proxy.session.out, &screen, Screen.apply);
            try t.expect(pair.proxy.known.items[1].slots.get(remote_controls).? != remote_controls);
        }
        try t.expectEqual([3]u32{ 1, 0, 1 }, [3]u32{ try colored(&screen, .{ 1, 0, 0 }), try colored(&screen, .{ 0, 0, 1 }), try colored(&screen, .{ 0, 1, 0 }) });
    }
    // A slot that is not for apps to define: an error for that app alone.
    pair.raw[0].source.out.clearRetainingCapacity();
    try pair.raw[0].say(.{ .define = .{ .slot = 3, .value = .{ .cell = .{ .number = 1 } } } });
    try t.expectEqual(.error_msg, wire.decodeFrame(pair.raw[0].source.out.items).?.header.msg_type);
    try t.expect(!pair.raw[0].source.lost);
    // Dropping one makes room for others.
    try pair.proxy.forget(&pair.raw[1].source);
    try t.expect(pair.proxy.free_slots.items.len >= 3);
}

const remote_controls: u32 = (@import("controls.zig").Controls{ .arena = undefined }).base;

/// How many boxes of this color are drawn.
fn colored(screen: *Screen, rgb: [3]f32) !u32 {
    const list = try screen.drawList(1);
    var n: u32 = 0;
    for (list.rects[0..list.rect_count]) |r| {
        const near = for (rgb, r.color[0..3]) |x, y| {
            if (@abs(x - y) > 0.02) break false;
        } else r.color[3] > 0.9;
        if (near) n += 1;
    }
    return n;
}

test "an app gets what it subscribed to, as often as it asked" {
    var pair: Pair = .{ .raw = .{ try .init(), try .init() } };
    defer for (&pair.raw) |*r| r.deinit();
    pair.proxy = try Proxy.create(t.allocator, .{ .width = 400, .height = 300, .time = 0 }, &pair, Pair.build);
    defer pair.proxy.destroy();
    var screen = try Screen.init(t.allocator, 400, 300);
    defer screen.deinit();
    const cells = remote.cells;
    var subs = [_]types.CellSubscription{ .{ .slot = cells.pointer, .debounce_ms = 50 }, .{ .slot = cells.scheme } };
    for (&pair.raw, 0..) |*r, i| {
        try r.say(.{ .subscribe = .{ .subscriptions = subs[i..] } });
        try r.say(.{ .tree = .{ .root = .{ .id = 1, .node_type = .box, .props = .{ .interactive = .clickable, .name = "b", .role = .button }, .children = &.{} } } });
    }
    try pair.proxy.start();
    try frames(&pair.proxy.session.out, &screen, Screen.apply);
    var up: std.ArrayList(u8) = .empty;
    defer up.deinit(t.allocator);
    try screen.environment(&up);
    try screen.setDark(true);
    for (&pair.raw) |*r| _ = try r.heard(0);
    for (0..5) |i| {
        _ = try screen.input(.{ .input = .{ .kind = .pointer_move, .x = 20, .y = 20 + @as(f32, @floatFromInt(i)) } });
        try screen.flush(&up);
        try frames(&up, pair.proxy, Proxy.receive);
    }
    // Both heard of the dark theme, and nobody of the pointer yet.
    const first = pair.raw[0].source.out.items.len;
    try t.expect(first > 0);
    try t.expectEqual(1, try pair.raw[1].heard(cells.scheme));
    try t.expectEqual(0, try pair.raw[0].heard(cells.pointer));
    try t.expectEqual(@as(?f64, 50), pair.proxy.wait());
    pair.proxy.session.view.time = 51;
    try pair.proxy.step(.frame);
    try t.expectEqual(1, try pair.raw[0].heard(cells.pointer));
    try t.expectEqual(0, try pair.raw[1].heard(cells.pointer));
    try t.expectEqual(@as(?f64, null), pair.proxy.wait());
}

/// An app with a window of its own that shows another one beside its controls.
const Home = struct {
    host: Host,
    proxy: *Proxy,
    far: *Far,
    count: u32 = 0,
    show: bool = true,
    view: ui_mod.View = .{ .width = 600, .height = 400 },

    fn turn(self: *Home, event: ui_mod.Event) !void {
        self.proxy.listen();
        try self.host.begin(self.view, event);
        try self.proxy.heard();
        while (try self.host.next()) |ui| {
            self.proxy.again();
            const top = ui.begin("home", .box, .{ .direction = .column, .flex = 1, .@"align" = .stretch });
            _ = top;
            if (w.button(ui, "own", .{ .label = "Own" })) self.count += 1;
            if (self.show) self.proxy.mount(ui, "app", &self.far.source, .{}).props.name = "app";
            ui.end();
        }
        _ = try self.host.finish();
        try self.proxy.settle();
    }

    fn act(self: *Home, event: ui_mod.Event) !void {
        try self.turn(event);
        for (0..10) |_| {
            const before = self.far.source.revision;
            const any = try self.far.carry();
            if (!any and before == self.far.source.revision) return;
            try self.turn(.none);
        }
        return error.NeverSettles;
    }

    fn where(self: *Home, role: types.Role, name: []const u8) ![2]f32 {
        const f = &self.host.frame.?;
        const all = try f.snapshot();
        const it = semantics.find(all.nodes, role, name) orelse return error.NotFound;
        return .{ it.bounds.x + it.bounds.width / 2, it.bounds.y + it.bounds.height / 2 };
    }

    fn click(self: *Home, role: types.Role, name: []const u8) !void {
        const p = try self.where(role, name);
        for ([_]types.InputKind{ .pointer_move, .pointer_down, .pointer_up }) |kind| try self.act(.{ .input = .{ .input = .{ .kind = kind, .x = p[0], .y = p[1], .buttons = if (kind == .pointer_down) 1 else 0 } } });
    }
};

test "an app in the window of another one, without a viewer between" {
    const far = try Far.create();
    defer far.destroy();
    var home: Home = .{ .host = try .init(t.allocator), .proxy = undefined, .far = far };
    defer home.host.deinit();
    home.proxy = try .attach(t.allocator, &home.host);
    defer home.proxy.destroy();
    try home.act(.none);
    try t.expectEqual(600, far.host.frame.?.size.width);
    try t.expect(far.host.frame.?.size.height < 400);

    // Clicks go to whom they are for.
    try home.click(.button, "Add");
    try home.click(.button, "Add");
    try home.click(.button, "Own");
    try t.expectEqual(2, far.app.count);
    try t.expectEqual(1, home.count);

    // Text, and Tab goes on into the app.
    try home.click(.textbox, "Name");
    for ([_][]const u8{ "A", "d", "a" }) |c| try home.act(.{ .input = .{ .text = .{ .value = c } } });
    try t.expectEqualStrings("Ada", far.app.name.get());
    try home.act(.{ .input = .{ .input = .{ .kind = .key, .key_name = "Backspace" } } });
    try t.expectEqualStrings("Ad", far.app.name.get());
    try home.act(.{ .input = .{ .input = .{ .kind = .key, .key_name = "Tab" } } });
    try home.act(.{ .input = .{ .input = .{ .kind = .key, .key_name = " " } } });
    try home.act(.{ .input = .{ .input = .{ .kind = .key, .key_name = " ", .phase = .release } } });
    try t.expect(far.app.verbose);

    // The wheel moves its table at once, and the app hears of it.
    const table = try home.where(.gridcell, "Part 3");
    try home.act(.{ .input = .{ .input = .{ .kind = .pointer_move, .x = table[0], .y = table[1] } } });
    try home.act(.{ .scroll = .{ 0, 3000 } });
    try t.expectError(error.NotFound, home.where(.gridcell, "Part 3"));
    try t.expect(std.math.isFinite((try home.where(.gridcell, "Part 105"))[1]));

    // Its dialog stays in it.
    try home.click(.button, "Settings");
    try t.expect(far.app.dialog);
    try home.click(.button, "Own");
    try t.expectEqual(2, home.count);
    try home.click(.button, "Close");
    try t.expect(!far.app.dialog);

    // It keeps its state while it is not shown.
    home.show = false;
    try home.act(.none);
    try home.act(.{ .input = .{ .text = .{ .value = "x" } } });
    home.show = true;
    try home.act(.none);
    try t.expectEqualStrings("Ad", far.app.name.get());
    try home.click(.button, "Add");
    try t.expectEqual(3, far.app.count);
}

/// Shows a picture, and how its reader writes times.
const Painter = struct {
    pixels: [4]u8 = .{ 1, 2, 3, 255 },
    shown: bool = true,

    fn build(ctx: *anyopaque, ui: *ui_mod.Ui) void {
        const self: *Painter = @ptrCast(@alignCast(ctx));
        if (self.shown) {
            ui.picture(300, 1, 1, &self.pixels);
            const image = ui.add("image", .image, .{ .role = .img, .name = "Picture" });
            image.props.picture = .{ .slot = 300 };
        } else ui.host.viewer.pictures.remove(300);
        const at = ui.clock();
        _ = w.text(ui, std.fmt.allocPrint(ui.arena, "{s} {d} {}", .{ at.zone, at.offset, at.twelve }) catch "");
    }
};

test "pictures and the reader's clock, through a proxy" {
    var app: Painter = .{};
    var host: Host = try .init(t.allocator);
    defer host.deinit();
    var session: remote.Session = .init(t.allocator, &host, .{ .width = 300, .height = 200 }, &app, Painter.build);
    defer session.deinit();
    try session.start();
    var source: Source = try .init(t.allocator);
    defer source.deinit();
    const Shell = struct {
        source: *Source,
        proxy: *Proxy = undefined,
        fn build(ctx: *anyopaque, ui: *ui_mod.Ui) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.proxy.mount(ui, "app", self.source, .{});
        }
    };
    var shell: Shell = .{ .source = &source };
    var proxy: *Proxy = try .create(t.allocator, .{ .width = 300, .height = 200 }, &shell, Shell.build);
    defer proxy.destroy();
    shell.proxy = proxy;
    var screen: Screen = try .init(t.allocator, 300, 200);
    defer screen.deinit();
    var up: std.ArrayList(u8) = .empty;
    defer up.deinit(t.allocator);
    const Carry = struct {
        fn all(s: *remote.Session, from: *Source, p: *Proxy, to: *Screen, back: *std.ArrayList(u8)) !void {
            for (0..8) |_| {
                try frames(&s.out, from, Source.receive);
                try p.refresh();
                try frames(&p.session.out, to, Screen.apply);
                try to.flush(back);
                try frames(back, p, Proxy.receive);
                try frames(&from.out, s, remote.Session.receive);
            }
        }
        fn shows(to: *Screen, text: []const u8) bool {
            var it = to.frame.?.tree.node_index.valueIterator();
            while (it.next()) |n| if (n.*.props.content) |c| if (std.mem.eql(u8, c, text)) return true;
            return false;
        }
        fn picture(to: *Screen) ?[]const u8 {
            var it = to.frame.?.tree.node_index.valueIterator();
            while (it.next()) |n| if (to.viewer.pictures.find(n.*.props.picture)) |p| return p.pixels[0..4];
            return null;
        }
    };
    try proxy.start();
    try Carry.all(&session, &source, proxy, &screen, &up);
    try screen.show();
    try t.expectEqualSlices(u8, &app.pixels, Carry.picture(&screen).?);
    try t.expect(Carry.shows(&screen, "UTC 0 false"));

    try screen.setClock(.{ .zone = "Asia/Kolkata", .offset = 330, .twelve = true });
    app.pixels[0] = 9;
    try Carry.all(&session, &source, proxy, &screen, &up);
    try screen.show();
    try t.expect(Carry.shows(&screen, "Asia/Kolkata 330 true"));
    try t.expectEqual(9, Carry.picture(&screen).?[0]);

    app.shown = false;
    try session.step(.none, null);
    try Carry.all(&session, &source, proxy, &screen, &up);
    try screen.show();
    try t.expectEqual(0, screen.viewer.pictures.map.count());
}
