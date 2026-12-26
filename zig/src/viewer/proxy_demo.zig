//! Two apps, a proxy that shows them side by side, and a viewer, each in a
//! process of its own, over Unix sockets. A second viewer looks on. One of the
//! apps is stopped halfway.
//!
//!     zig build proxy-demo -Doptimize=ReleaseFast
const std = @import("std");
const viewport = @import("viewport");
const transport = viewport.transport;
const semantics = viewport.semantics;
const Conn = transport.Conn;
const Screen = viewport.remote_viewer.Screen;
const App = viewport.remote_app.App;
const Proxy = viewport.proxy.Proxy;
const Source = viewport.proxy.Source;
const w = viewport.widgets;
const serve = @import("remote_demo.zig").serve;
const Gpa = std.mem.Allocator;
const Timer = viewport.platform.Timer;

const Path = struct {
    bytes: [96]u8 = undefined,
    len: usize,

    fn init(name: []const u8) !Path {
        var p: Path = .{ .len = 0 };
        p.len = (try std.fmt.bufPrint(&p.bytes, "{s}/viewport-{s}-{d}.sock", .{ viewport.platform.getenv("XDG_RUNTIME_DIR") orelse ".", name, std.c.getpid() })).len;
        return p;
    }

    fn get(p: *const Path) []const u8 {
        return p.bytes[0..p.len];
    }

    fn remove(p: *Path) void {
        p.bytes[p.len] = 0;
        _ = std.c.unlink(p.bytes[0..p.len :0]);
    }
};

/// Run `work` in a process of its own.
fn apart(comptime work: anytype, args: anytype) !c_int {
    const child = std.c.fork();
    if (child < 0) return error.System;
    if (child > 0) return child;
    @call(.auto, work, args) catch |err| {
        std.debug.print("{t}\n", .{err});
        std.c._exit(1);
    };
    std.c._exit(0);
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    var debug: std.heap.DebugAllocator(.{}) = .init;
    defer _ = debug.deinit();
    const gpa = debug.allocator();
    var paths = [_]Path{ try .init("left"), try .init("right"), try .init("alone"), try .init("proxy") };
    defer for (&paths) |*p| p.remove();
    var listeners: [4]transport.Listener = undefined;
    for (&listeners, &paths) |*l, *p| l.* = try .init(p.get());
    var children: [4]c_int = undefined;
    for (children[0..3], listeners[0..3]) |*child, *l| child.* = try apart(serve, .{ std.heap.smp_allocator, l });
    children[3] = try apart(run, .{ std.heap.smp_allocator, &listeners[3], paths[0].get(), paths[1].get() });
    for (&listeners) |*l| l.close();
    defer for (children) |child| {
        _ = std.c.kill(child, .TERM);
        var status: c_int = 0;
        _ = std.c.waitpid(child, &status, 0);
    };

    var user = try User.init(gpa, paths[3].get(), 1000, 600);
    defer user.deinit();
    try user.expect("two apps side by side", .{ 2, "Count: 0" });
    var guest = try User.init(gpa, paths[3].get(), 700, 500);
    defer guest.deinit();
    try guest.expect("a second viewer, who looks on", .{ 2, "Count: 0" });
    try user.click("left", .button, "Add");
    try user.expect("clicked on the left", .{ 1, "Count: 1" });
    try user.click("right", .button, "Add");
    try user.click("right", .button, "Add");
    try user.expect("clicked twice on the right", .{ 1, "Count: 2" });
    try guest.expect("the second viewer sees both", .{ 1, "Count: 2" });
    try user.click("right", .textbox, "Name");
    for ([_][]const u8{ "A", "d", "a" }) |c| try user.input(.{ .text = .{ .value = c } });
    try user.expect("typed on the right", .{ 1, "Hello, Ada" });
    try guest.click("right", .button, "Add");
    try guest.click("left", .button, "Add");
    try user.click("left", .button, "Add");
    try user.expect("the second viewer clicked, to no effect", .{ 2, "Count: 2" });

    // The same clicks, with and without the proxy between.
    var alone = try User.init(gpa, paths[2].get(), 500, 560);
    defer alone.deinit();
    const direct = try alone.time(null);
    const through = try user.time("left");
    std.debug.print("     a click until it shows: {d} us without a proxy, {d} us with it and two viewers (median of {d})\n", .{ direct, through, CLICKS });

    _ = std.c.kill(children[0], .KILL);
    try user.expect("stopped the app on the left", .{ 1, "This app has ended" });
    try user.click("right", .button, "Add");
    try user.expect("the one on the right goes on", .{ 1, "Count: 3" });
    try guest.expect("also for the second viewer", .{ 1, "Count: 3" });
    std.debug.print("all passed\n", .{});
}

const CLICKS = 200;

// ── The proxy ──────────────────────────────────────────────────────

const Line = struct { source: Source, conn: Conn };

/// The shell: a title over each app, and a divider between them.
const Shell = struct {
    lines: *[2]Line,
    split: f32 = 50,
    proxy: *Proxy = undefined,
    conn: Conn = undefined,

    fn build(ctx: *anyopaque, ui: *viewport.ui.Ui) void {
        const self: *Shell = @ptrCast(@alignCast(ctx));
        _ = ui.begin("panes", .box, .{ .direction = .row, .flex = 1, .@"align" = .stretch });
        defer ui.end();
        for (self.lines, [_][]const u8{ "left", "right" }, 0..) |*line, name, i| {
            if (i == 1) if (w.splitter(ui, "split", .{ .name = "Split", .percent = self.split })) |p| {
                self.split = p;
            };
            const pane = ui.begin(name, .box, .{ .direction = .column, .@"align" = .stretch });
            defer ui.end();
            ui.look(pane).flex = if (i == 0) self.split else 100 - self.split;
            _ = w.text(ui, if (line.source.lost) "This app has ended" else name);
            self.proxy.mount(ui, "app", &line.source, .{}).props.name = name;
        }
    }
};

fn run(gpa: Gpa, listener: *transport.Listener, left: []const u8, right: []const u8) !void {
    var lines = [_]Line{ .{ .source = try .init(gpa), .conn = try connect(left) }, .{ .source = try .init(gpa), .conn = try connect(right) } };
    const clock: Timer = .start();
    var room: [2]Shell = undefined;
    var shells: []Shell = room[0..0];
    // Waits like a connection does.
    const door: Conn = .{ .fd = listener.fd };
    while (true) {
        try send(&lines, shells);
        var conns: [5]*const Conn = undefined;
        var n: usize = 0;
        for (&lines) |*l| if (!l.source.lost) {
            conns[n] = &l.conn;
            n += 1;
        };
        var least: ?f64 = null;
        for (shells) |*s| {
            conns[n] = &s.conn;
            n += 1;
            s.proxy.session.view.time = ms(clock);
            if (s.proxy.wait()) |x| least = @min(x, least orelse x);
        }
        if (shells.len < room.len) {
            conns[n] = &door;
            n += 1;
        }
        if (!try transport.wait(conns[0..n], if (least) |x| @intFromFloat(@min(60_000, @max(16, x))) else -1)) {
            for (shells) |*s| {
                s.proxy.session.view.time = ms(clock);
                try s.proxy.step(.frame);
            }
            continue;
        }
        if (shells.len < room.len and try door.ready(0)) {
            shells = room[0 .. shells.len + 1];
            const shell = &shells[shells.len - 1];
            shell.* = .{ .lines = &lines, .conn = try listener.accept() };
            shell.proxy = try Proxy.create(gpa, .{ .width = 800, .height = 600, .time = ms(clock) }, shell, Shell.build);
            try shell.proxy.start();
        }
        if (!try take(gpa, &lines, shells, ms(clock))) return;
    }
}

fn ms(clock: Timer) f64 {
    return @as(f64, @floatFromInt(clock.read())) / 1e6;
}

/// Everything that has arrived. False when a viewer has gone.
fn take(gpa: Gpa, lines: *[2]Line, shells: []Shell, now: f64) !bool {
    for (shells) |*s| {
        s.proxy.session.view.time = now;
        while (try s.conn.ready(0)) {
            const m = try s.conn.receive(gpa) orelse return false;
            defer gpa.free(m.payload);
            try s.proxy.receive(m.header, m.payload);
        }
    }
    for (lines) |*l| while (!l.source.lost and try l.conn.ready(0)) {
        const m = (l.conn.receive(gpa) catch null) orelse {
            l.source.close();
            break;
        };
        defer gpa.free(m.payload);
        l.source.receive(m.header, m.payload) catch |err| std.debug.print("app: {t}\n", .{err});
    };
    for (shells) |*s| try s.proxy.refresh();
    return true;
}

fn send(lines: *[2]Line, shells: []Shell) !void {
    for (lines) |*l| {
        if (!l.source.lost) l.conn.send(l.source.out.items) catch l.source.close();
        l.source.out.clearRetainingCapacity();
    }
    for (shells) |*s| {
        try s.conn.send(s.proxy.session.out.items);
        s.proxy.session.out.clearRetainingCapacity();
    }
}

fn connect(path: []const u8) !Conn {
    for (0..200) |_| return Conn.connect(path) catch {
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 10_000_000 }, null);
        continue;
    };
    return error.NoApp;
}

// ── A viewer ───────────────────────────────────────────────────────

const User = struct {
    gpa: Gpa,
    conn: Conn,
    screen: Screen,
    out: std.ArrayList(u8) = .empty,

    fn init(gpa: Gpa, path: []const u8, width: u32, height: u32) !User {
        var self: User = .{ .gpa = gpa, .conn = try connect(path), .screen = try Screen.init(gpa, width, height) };
        try self.screen.environment(&self.out);
        try self.flush();
        return self;
    }

    fn deinit(self: *User) void {
        self.conn.close();
        self.screen.deinit();
        self.out.deinit(self.gpa);
    }

    fn flush(self: *User) !void {
        try self.screen.flush(&self.out);
        try self.conn.send(self.out.items);
        self.out.clearRetainingCapacity();
    }

    fn input(self: *User, event: viewport.interaction.Event) !void {
        _ = try self.screen.input(event);
        try self.flush();
    }

    fn click(self: *User, app: ?[]const u8, role: viewport.types.Role, name: []const u8) !void {
        const at = try self.where(app, role, name) orelse return error.NotOnScreen;
        for ([_]viewport.InputKind{ .pointer_move, .pointer_down, .pointer_up }) |kind| {
            try self.input(.{ .input = .{ .kind = kind, .x = at[0], .y = at[1], .buttons = if (kind == .pointer_down) 1 else 0 } });
        }
    }

    fn where(self: *User, app: ?[]const u8, role: viewport.types.Role, name: []const u8) !?[2]f32 {
        const shown = (try self.screen.snapshot()).nodes;
        const area = if (app) |a| (semantics.find(shown, .group, a) orelse return null).bounds else viewport.types.ComputedLayout{ .width = 1e6, .height = 1e6 };
        for (shown) |it| if (it.role == role and std.mem.eql(u8, it.name, name)) {
            const at = [2]f32{ it.bounds.x + it.bounds.width / 2, it.bounds.y + it.bounds.height / 2 };
            if (at[0] >= area.x and at[0] < area.x + area.width and at[1] >= area.y and at[1] < area.y + area.height) return at;
        };
        return null;
    }

    fn count(self: *User, text: []const u8) usize {
        var n: usize = 0;
        var it = (self.screen.frame orelse return 0).tree.node_index.valueIterator();
        while (it.next()) |node| if (node.*.props.content) |c| {
            if (std.mem.eql(u8, c, text)) n += 1;
        };
        return n;
    }

    /// Wait until `text` is on screen so many times.
    fn until(self: *User, times: usize, text: []const u8) !bool {
        const clock: Timer = .start();
        while (self.count(text) != times) {
            if (ms(clock) > 3000) return false;
            if (!try self.conn.ready(100)) continue;
            const m = try self.conn.receive(self.gpa) orelse return error.Gone;
            defer self.gpa.free(m.payload);
            try self.screen.apply(m.header, m.payload);
        }
        return true;
    }

    fn expect(self: *User, what: []const u8, shows: struct { usize, []const u8 }) !void {
        const ok = try self.until(shows[0], shows[1]);
        std.debug.print("{s} {s}\n", .{ if (ok) "ok  " else "FAIL", what });
        if (!ok) return error.CheckFailed;
    }

    /// The median time of a click on Add, in microseconds.
    fn time(self: *User, app: ?[]const u8) !u64 {
        if (!try self.until(1, "Parts") and app == null) return error.CheckFailed;
        var took: [CLICKS]u64 = undefined;
        // From a number that nobody else shows.
        try self.click(app, .button, "Reset");
        if (!try self.until(1, "Count: 0")) return error.CheckFailed;
        for (&took, 1..) |*to, i| {
            var buffer: [16]u8 = undefined;
            const text = try std.fmt.bufPrint(&buffer, "Count: {d}", .{i});
            const others: usize = if (app != null and i == 2) 2 else 1;
            const clock: Timer = .start();
            try self.click(app, .button, "Add");
            if (!try self.until(others, text)) return error.CheckFailed;
            to.* = clock.read() / 1000;
        }
        std.mem.sort(u64, &took, {}, std.sort.asc(u64));
        return took[CLICKS / 2];
    }
};
