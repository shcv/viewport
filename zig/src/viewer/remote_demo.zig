//! An app and a headless viewer in two processes, over a Unix socket.
//!
//!     zig build remote-demo                      both, with a scripted user
//!     zig-out/bin/viewport-remote-demo app PATH  only the app
//!     zig-out/bin/viewport-remote-demo view PATH only the scripted viewer
//!
//! The app answers every message with an empty PATCH at the end, so that the
//! script knows when to look. The protocol does not need that.
const std = @import("std");
const viewport = @import("viewport");
const transport = viewport.transport;
const wire = viewport.wire;
const semantics = viewport.semantics;
const interaction = viewport.interaction;
const Screen = viewport.remote_viewer.Screen;
const App = viewport.remote_app.App;
const Gpa = std.mem.Allocator;

pub fn main(init: std.process.Init) !void {
    var debug: std.heap.DebugAllocator(.{}) = .init;
    defer _ = debug.deinit();
    const gpa = debug.allocator();
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next();
    const role = args.next();
    var buffer: [96]u8 = undefined;
    const path = args.next() orelse try std.fmt.bufPrint(&buffer, "{s}/viewport-demo-{d}.sock", .{ viewport.platform.getenv("XDG_RUNTIME_DIR") orelse ".", std.c.getpid() });

    if (role) |r| {
        if (std.mem.eql(u8, r, "app")) {
            var listener = try transport.Listener.init(path);
            defer listener.close();
            return serve(gpa, &listener);
        }
        if (std.mem.eql(u8, r, "view")) return view(gpa, path);
        return error.UnknownRole;
    }
    var listener = try transport.Listener.init(path);
    const name = try gpa.dupeZ(u8, path);
    defer {
        _ = std.c.unlink(name);
        gpa.free(name);
    }
    const child = std.c.fork();
    if (child < 0) return error.System;
    if (child == 0) {
        serve(gpa, &listener) catch |err| {
            std.debug.print("app: {t}\n", .{err});
            std.c._exit(1);
        };
        std.c._exit(0);
    }
    listener.close();
    const result = view(gpa, path);
    var status: c_int = 0;
    _ = std.c.waitpid(child, &status, 0);
    try result;
    if (status != 0) return error.AppFailed;
}

/// The app's process: one viewer, until it goes.
pub fn serve(gpa: Gpa, listener: *transport.Listener) !void {
    var conn = try listener.accept();
    defer conn.close();
    var app = try App.init(gpa, viewport.remote_app.ROWS);
    defer app.deinit(gpa);
    var host = try viewport.ui.Host.init(gpa);
    defer host.deinit();
    const clock = viewport.platform.Timer.start();
    var session: viewport.remote.Session = .init(gpa, &host, .{ .width = 800, .height = 600, .time = 0 }, &app, App.build);
    defer session.deinit();
    try session.start();
    try acknowledge(gpa, &session);
    while (true) {
        try conn.send(session.out.items);
        session.out.clearRetainingCapacity();
        // Tooltips and such want the app back after a while.
        session.view.time = milliseconds(clock);
        const wait: i32 = if (host.wait()) |ms| @intFromFloat(@min(60_000, @max(16, ms))) else -1;
        if (!try conn.ready(wait)) {
            session.view.time = milliseconds(clock);
            try session.step(.frame, null);
            continue;
        }
        const message = try conn.receive(gpa) orelse return;
        defer gpa.free(message.payload);
        session.view.time = milliseconds(clock);
        try session.receive(message.header, message.payload);
        try acknowledge(gpa, &session);
    }
}

fn milliseconds(clock: viewport.platform.Timer) f64 {
    return @as(f64, @floatFromInt(clock.read())) / 1e6;
}

fn acknowledge(gpa: Gpa, session: *viewport.remote.Session) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try session.sender.write(arena.allocator(), .{ .patch = .{ .ops = &.{} } }, &session.out);
}

/// The viewer's side, with a user who does what the script says.
const User = struct {
    gpa: Gpa,
    conn: transport.Conn,
    screen: Screen,
    out: std.ArrayList(u8) = .empty,
    checks: usize = 0,
    clock: viewport.platform.Timer = undefined,
    sent: u64 = 0,
    received: u64 = 0,

    /// Apply what arrives until the app has answered `count` messages.
    fn sync(self: *User, count: usize) !void {
        var left = count;
        while (left > 0) {
            const message = try self.conn.receive(self.gpa) orelse return error.AppGone;
            defer self.gpa.free(message.payload);
            if (message.header.msg_type == .patch and message.payload.len == 0) {
                left -= 1;
            } else try self.screen.apply(message.header, message.payload);
        }
    }

    fn send(self: *User) !void {
        var count: usize = 0;
        var left: []const u8 = self.out.items;
        while (wire.decodeFrame(left)) |f| : (count += 1) left = left[wire.HEADER_SIZE + f.payload.len ..];
        try self.conn.send(self.out.items);
        self.out.clearRetainingCapacity();
        try self.sync(count);
    }

    fn input(self: *User, event: interaction.Event) !void {
        _ = try self.screen.input(event);
        try self.screen.flush(&self.out);
        try self.send();
    }

    fn pointer(self: *User, kind: viewport.InputKind, at: [2]f32) !void {
        try self.input(.{ .input = .{ .kind = kind, .x = at[0], .y = at[1], .buttons = if (kind == .pointer_down) 1 else 0 } });
    }

    fn where(self: *User, role: viewport.types.Role, name: []const u8) !?[2]f32 {
        const item = semantics.find((try self.screen.snapshot()).nodes, role, name) orelse return null;
        return .{ item.bounds.x + item.bounds.width / 2, item.bounds.y + item.bounds.height / 2 };
    }

    fn click(self: *User, role: viewport.types.Role, name: []const u8) !void {
        const at = try self.where(role, name) orelse return error.NotOnScreen;
        try self.pointer(.pointer_move, at);
        try self.pointer(.pointer_down, at);
        try self.pointer(.pointer_up, at);
    }

    fn key(self: *User, name: []const u8) !void {
        try self.input(.{ .input = .{ .kind = .key, .key_name = name } });
    }

    fn write(self: *User, text: []const u8) !void {
        try self.input(.{ .text = .{ .value = text } });
    }

    fn shows(self: *User, content: []const u8) bool {
        const tree = &(self.screen.frame orelse return false).tree;
        var it = tree.node_index.valueIterator();
        while (it.next()) |n| if (n.*.props.content) |c| if (std.mem.eql(u8, c, content)) return true;
        return false;
    }

    /// Report a step: whether what it should show is there, and what it took.
    fn expect(self: *User, what: []const u8, ok: bool) !void {
        const draw = try self.screen.drawList(1);
        std.debug.print("{s} {s:<44} up {d:>5} B, down {d:>6} B, {d:>6} us; {d} rects, {d} glyphs\n", .{
            if (ok) "ok  " else "FAIL",                  what,            self.conn.sent - self.sent, self.conn.received - self.received,
            self.clock.read() / 1000, draw.rect_count, draw.glyph_count,
        });
        self.sent = self.conn.sent;
        self.received = self.conn.received;
        self.clock = .start();
        self.checks += 1;
        if (!ok) return error.CheckFailed;
    }
};

fn view(gpa: Gpa, path: []const u8) !void {
    const conn = for (0..200) |_| {
        break transport.Conn.connect(path) catch {
            _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 10_000_000 }, null);
            continue;
        };
    } else return error.NoApp;
    var user: User = .{ .gpa = gpa, .conn = conn, .screen = try Screen.init(gpa, 800, 600), .clock = .start() };
    defer {
        user.conn.close();
        user.screen.deinit();
        user.out.deinit(gpa);
    }
    try user.sync(1);
    try user.screen.environment(&user.out);
    try user.send();
    try user.expect("first frame", user.shows("Count: 0") and user.shows("Part 0"));

    try user.click(.button, "Add");
    try user.click(.button, "Add");
    try user.expect("two clicks on Add", user.shows("Count: 2"));
    try user.click(.textbox, "Name");
    for ([_][]const u8{ "A", "d", "a" }) |c| try user.write(c);
    try user.expect("typed a name", user.shows("Hello, Ada"));
    try user.click(.checkbox, "Verbose");
    const box = semantics.find((try user.screen.snapshot()).nodes, .checkbox, "Verbose").?;
    try user.expect("checked a box", box.checked);
    try user.click(.button, "Settings");
    try user.expect("opened the dialog", try user.where(.dialog, "Settings") != null);
    try user.write("Walls");
    try user.key("Escape");
    try user.expect("typed in it and pressed Escape", try user.where(.dialog, "Settings") == null and user.shows("Title: Walls"));
    try user.click(.columnheader, "Price");
    try user.click(.columnheader, "Price");
    try user.expect("sorted 100,000 rows by price, down", user.shows("1000.02"));
    try user.pointer(.pointer_move, .{ 100, 400 });
    try user.screen.scroll(0, 32);
    try user.screen.flush(&user.out);
    try user.send();
    try user.expect("scrolled by a row", user.shows("999.97") or user.shows("1000.01"));
    for (0..3) |_| {
        try user.screen.scroll(0, 320);
        try user.screen.flush(&user.out);
        try user.send();
    }
    try user.expect("scrolled three pages", !user.shows("1000.02"));
    try user.screen.resize(500, 420, &user.out);
    try user.send();
    try user.expect("made the window smaller", user.shows("Count: 2"));
    try user.screen.setDark(true);
    try user.screen.flush(&user.out);
    try user.send();
    try user.expect("switched to dark", user.shows("Count: 2"));
    std.debug.print("{d} checks passed\n", .{user.checks});
}
