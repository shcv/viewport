//! What an app and viewer apart cost (specs/remote.md).
//!
//!     zig build remote-bench -Doptimize=ReleaseFast
//!
//! Both sides run in one thread, with the bytes passed by hand, so the times
//! are of the work alone.
const std = @import("std");
const viewport = @import("viewport");
const wire = viewport.wire;
const semantics = viewport.semantics;
const interaction = viewport.interaction;
const Screen = viewport.remote_viewer.Screen;
const Session = viewport.remote.Session;
const App = viewport.remote_app.App;
const Host = viewport.ui.Host;
const Event = viewport.ui.Event;
const Timer = viewport.platform.Timer;
const Gpa = std.mem.Allocator;

const stages = [_][]const u8{ "input", "build", "diff", "encode", "decode", "apply", "layout", "draw", "remote", "local" };
const Sample = struct { ns: [stages.len]u64 = @splat(0), up: u64 = 0, down: u64 = 0, messages: u64 = 0 };

const Bench = struct {
    gpa: Gpa,
    app: App,
    host: Host,
    session: Session,
    screen: Screen,
    /// The same app in process.
    here: App,
    direct: Host,
    up: std.ArrayList(u8) = .empty,
    now: Sample = .{},

    fn create(gpa: Gpa, whole: bool) !*Bench {
        const self = try gpa.create(Bench);
        self.* = .{
            .gpa = gpa,
            .app = try App.init(gpa, viewport.remote_app.ROWS),
            .here = try App.init(gpa, viewport.remote_app.ROWS),
            .host = try Host.init(gpa),
            .direct = try Host.init(gpa),
            .screen = try Screen.init(gpa, 800, 600),
            .session = undefined,
        };
        self.session = .init(gpa, &self.host, .{ .width = 800, .height = 600 }, &self.app, App.build);
        self.session.sender.whole = whole;
        try self.session.start();
        try self.deliver();
        try self.local(.none);
        return self;
    }

    fn destroy(self: *Bench) void {
        self.session.deinit();
        self.screen.deinit();
        self.host.deinit();
        self.direct.deinit();
        self.app.deinit(self.gpa);
        self.here.deinit(self.gpa);
        self.up.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn local(self: *Bench, event: Event) !void {
        try self.direct.begin(.{ .width = 800, .height = 600 }, event);
        while (try self.direct.next()) |ui| App.build(&self.here, ui);
        _ = try self.direct.finish();
    }

    fn deliver(self: *Bench) !void {
        var left: []const u8 = self.session.out.items;
        self.now.down += left.len;
        while (wire.decodeFrame(left)) |f| {
            try self.screen.apply(f.header, f.payload);
            self.now.messages += 1;
            left = left[wire.HEADER_SIZE + f.payload.len ..];
        }
        self.session.out.clearRetainingCapacity();
    }

    /// From what the viewer wrote to what it shows.
    fn round(self: *Bench) !void {
        const timer: Timer = .start();
        try self.screen.flush(&self.up);
        self.now.ns[0] += timer.read();
        var left: []const u8 = self.up.items;
        self.now.up += left.len;
        while (wire.decodeFrame(left)) |f| {
            try self.session.receive(f.header, f.payload);
            self.now.messages += 1;
            left = left[wire.HEADER_SIZE + f.payload.len ..];
        }
        self.up.clearRetainingCapacity();
        try self.deliver();
    }

    fn input(self: *Bench, event: interaction.Event) !void {
        var timer: Timer = .start();
        _ = try self.screen.input(event);
        self.now.ns[0] += timer.read();
        try self.round();
        timer = .start();
        try self.local(.{ .input = event });
        self.now.ns[9] += timer.read();
    }

    fn scroll(self: *Bench, dy: f32) !void {
        var timer: Timer = .start();
        try self.screen.scroll(0, dy);
        self.now.ns[0] += timer.read();
        try self.round();
        timer = .start();
        try self.local(.{ .scroll = .{ 0, dy } });
        self.now.ns[9] += timer.read();
    }

    fn at(self: *Bench, role: viewport.types.Role, name: []const u8) ![2]f32 {
        const item = semantics.find((try self.screen.snapshot()).nodes, role, name) orelse return error.NotFound;
        return .{ item.bounds.x + item.bounds.width / 2, item.bounds.y + item.bounds.height / 2 };
    }

    fn pointer(self: *Bench, kind: viewport.InputKind, p: [2]f32) !void {
        try self.input(.{ .input = .{ .kind = kind, .x = p[0], .y = p[1], .buttons = if (kind == .pointer_down) 1 else 0 } });
    }

    fn click(self: *Bench, p: [2]f32) !void {
        try self.pointer(.pointer_down, p);
        try self.pointer(.pointer_up, p);
    }

    fn reset(self: *Bench) void {
        self.now = .{};
        self.session.build_ns = 0;
        self.session.sender.diff_ns = 0;
        self.session.sender.encode_ns = 0;
        self.screen.mirror.decode_ns = 0;
        self.screen.mirror.apply_ns = 0;
        self.screen.layout_ns = 0;
    }

    /// What was measured since `reset`, with the drawing that follows.
    fn take(self: *Bench) !Sample {
        var s = self.now;
        var timer: Timer = .start();
        _ = try self.screen.drawList(1);
        s.ns[7] = timer.read();
        s.ns[1] = self.session.build_ns;
        s.ns[2] = self.session.sender.diff_ns;
        s.ns[3] = self.session.sender.encode_ns;
        s.ns[4] = self.screen.mirror.decode_ns;
        s.ns[5] = self.screen.mirror.apply_ns;
        s.ns[6] = self.screen.layout_ns;
        for ([_]usize{ 0, 1, 2, 3, 4, 5, 6, 7 }) |i| s.ns[8] += s.ns[i];
        // In process, the same frame is laid out in the build, and drawn.
        timer = .start();
        _ = try self.direct.frame.?.drawList(1);
        s.ns[9] += timer.read();
        return s;
    }
};

const Case = struct {
    name: []const u8,
    count: usize,
    /// Run once, then `before` and `run` for each sample. Only `run` counts.
    setup: *const fn (*Bench) anyerror!void = nothing,
    before: *const fn (*Bench, usize) anyerror!void = nothingAt,
    run: *const fn (*Bench, usize) anyerror!void,

    fn nothing(_: *Bench) anyerror!void {}
    fn nothingAt(_: *Bench, _: usize) anyerror!void {}
};

const cases = struct {
    fn idle(b: *Bench, _: usize) anyerror!void {
        try b.session.step(.none, null);
        try b.deliver();
        const timer: Timer = .start();
        try b.local(.none);
        b.now.ns[9] += timer.read();
    }

    fn focusName(b: *Bench) anyerror!void {
        try b.click(try b.at(.textbox, "Name"));
    }

    fn keystroke(b: *Bench, i: usize) anyerror!void {
        // Type eight letters, and take them out again.
        if (i % 16 < 8) return b.input(.{ .text = .{ .value = "a" } });
        try b.input(.{ .input = .{ .kind = .key, .key_name = "Backspace" } });
    }

    fn hover(b: *Bench, i: usize) anyerror!void {
        const p = try std.math.mod(usize, i, 2);
        try b.pointer(.pointer_move, if (p == 0) .{ 30, 48 } else .{ 30, 88 });
    }

    fn press(b: *Bench, _: usize) anyerror!void {
        try b.click(.{ 30, 48 });
    }

    fn openDialog(b: *Bench, _: usize) anyerror!void {
        try b.click(try b.at(.button, "Settings"));
    }

    fn closeDialog(b: *Bench, i: usize) anyerror!void {
        if (i > 0) try b.input(.{ .input = .{ .kind = .key, .key_name = "Escape" } });
        // Away from the button, so that its tooltip goes.
        try b.pointer(.pointer_move, .{ 500, 100 });
    }

    fn overTable(b: *Bench) anyerror!void {
        try b.pointer(.pointer_move, .{ 100, 400 });
    }

    fn row(b: *Bench, _: usize) anyerror!void {
        try b.scroll(32);
    }

    fn page(b: *Bench, _: usize) anyerror!void {
        try b.scroll(384);
    }

    fn sort(b: *Bench, _: usize) anyerror!void {
        try b.click(try b.at(.columnheader, "Price"));
    }

    fn first(b: *Bench, _: usize) anyerror!void {
        try b.session.start();
        try b.deliver();
        const timer: Timer = .start();
        try b.local(.none);
        b.now.ns[9] += timer.read();
    }

    fn fresh(b: *Bench, _: usize) anyerror!void {
        b.screen.deinit();
        b.screen = try Screen.init(b.gpa, 800, 600);
        b.direct.deinit();
        b.direct = try Host.init(b.gpa);
    }
};

const list = [_]Case{
    .{ .name = "idle frame", .count = 2000, .run = cases.idle },
    .{ .name = "keystroke", .count = 2000, .setup = cases.focusName, .run = cases.keystroke },
    .{ .name = "hover", .count = 2000, .run = cases.hover },
    .{ .name = "button press", .count = 1000, .run = cases.press },
    .{ .name = "dialog open", .count = 500, .before = cases.closeDialog, .run = cases.openDialog },
    .{ .name = "scroll a row", .count = 2000, .setup = cases.overTable, .run = cases.row },
    .{ .name = "scroll a page", .count = 1000, .setup = cases.overTable, .run = cases.page },
    .{ .name = "sort 100,000 rows", .count = 100, .run = cases.sort },
    .{ .name = "first frame", .count = 500, .before = cases.fresh, .run = cases.first },
};

fn percentile(values: []u64, p: f64) f64 {
    std.mem.sort(u64, values, {}, std.sort.asc(u64));
    const i: usize = @intFromFloat(@ceil(p * @as(f64, @floatFromInt(values.len))) - 1);
    return @as(f64, @floatFromInt(values[@min(i, values.len - 1)])) / 1000;
}

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.smp_allocator;
    _ = init;
    std.debug.print("Times in microseconds, median / p99. Bytes and messages are medians, both ways.\n", .{});
    for ([_]bool{ false, true }) |whole| {
        std.debug.print("\n== {s} ==\n{s:<18}{s:>5}{s:>9}{s:>8}{s:>5}", .{ if (whole) "the whole tree every frame" else "TREE once, then PATCH", "", "n", "up B", "down B", "msg" });
        for (stages) |s| std.debug.print("{s:>14}", .{s});
        std.debug.print("\n", .{});
        for (list) |case| {
            const b = try Bench.create(gpa, whole);
            defer b.destroy();
            try case.setup(b);
            const samples = try gpa.alloc(Sample, case.count);
            defer gpa.free(samples);
            const warm = @min(20, case.count / 4);
            for (0..warm + case.count) |i| {
                try case.before(b, i);
                b.reset();
                try case.run(b, i);
                const s = try b.take();
                if (i >= warm) samples[i - warm] = s;
            }
            const values = try gpa.alloc(u64, case.count);
            defer gpa.free(values);
            std.debug.print("{s:<18}{d:>5}", .{ case.name, case.count });
            inline for (.{ "up", "down", "messages" }, .{ 9, 8, 5 }) |field, width| {
                for (values, samples) |*v, s| v.* = @field(s, field);
                std.mem.sort(u64, values, {}, std.sort.asc(u64));
                var buffer: [16]u8 = undefined;
                std.debug.print("{s:>[1]}", .{ try std.fmt.bufPrint(&buffer, "{d}", .{values[values.len / 2]}), width });
            }
            for (0..stages.len) |k| {
                for (values, samples) |*v, s| v.* = s.ns[k];
                var buffer: [32]u8 = undefined;
                std.debug.print("{s:>14}", .{try std.fmt.bufPrint(&buffer, "{d:.0}/{d:.0}", .{ percentile(values, 0.5), percentile(values, 0.99) })});
            }
            std.debug.print("\n", .{});
        }
    }
    try latency(gpa);
}

// ── A slow connection ──────────────────────────────────────────────

/// Bytes on their way, with when they arrive.
const Line = struct {
    queue: std.ArrayList(struct { at: f64, bytes: []u8 }) = .empty,

    fn send(self: *Line, gpa: Gpa, now: f64, delay: f64, bytes: *std.ArrayList(u8)) !void {
        if (bytes.items.len > 0) try self.queue.append(gpa, .{ .at = now + delay, .bytes = try bytes.toOwnedSlice(gpa) });
    }

    fn arrived(self: *Line, now: f64) ?[]u8 {
        if (self.queue.items.len == 0 or self.queue.items[0].at > now) return null;
        return self.queue.orderedRemove(0).bytes;
    }
};

const Slow = struct {
    b: *Bench,
    up: Line = .{},
    down: Line = .{},
    now: f64 = 0,
    delay: f64,
    /// Bytes from the app.
    received: usize = 0,

    fn tick(self: *Slow, ms: f64) !void {
        const end = self.now + ms;
        while (self.now < end) {
            self.now += 1;
            self.b.screen.now = self.now;
            const gpa = self.b.gpa;
            while (self.up.arrived(self.now)) |bytes| {
                defer gpa.free(bytes);
                var left: []const u8 = bytes;
                while (wire.decodeFrame(left)) |f| {
                    try self.b.session.receive(f.header, f.payload);
                    left = left[wire.HEADER_SIZE + f.payload.len ..];
                }
                self.received += self.b.session.out.items.len;
                try self.down.send(gpa, self.now, self.delay, &self.b.session.out);
            }
            while (self.down.arrived(self.now)) |bytes| {
                defer gpa.free(bytes);
                var left: []const u8 = bytes;
                while (wire.decodeFrame(left)) |f| {
                    try self.b.screen.apply(f.header, f.payload);
                    left = left[wire.HEADER_SIZE + f.payload.len ..];
                }
            }
        }
    }

    fn send(self: *Slow) !void {
        try self.b.screen.flush(&self.b.up);
        try self.up.send(self.b.gpa, self.now, self.delay, &self.b.up);
    }

    fn input(self: *Slow, event: interaction.Event) !void {
        _ = try self.b.screen.input(event);
        try self.send();
    }

    fn shows(self: *Slow, content: []const u8) bool {
        var it = self.b.screen.frame.?.tree.node_index.valueIterator();
        while (it.next()) |n| if (n.*.props.content) |c| if (std.mem.eql(u8, c, content)) return true;
        return false;
    }

    /// How long until `content` is on screen.
    fn until(self: *Slow, content: []const u8) !f64 {
        const start = self.now;
        while (!self.shows(content)) {
            if (self.now - start > 5000) return error.NeverShown;
            try self.tick(1);
        }
        return self.now - start;
    }

    fn top(self: *Slow) f32 {
        var out: f32 = 0;
        var it = self.b.screen.frame.?.tree.node_index.valueIterator();
        while (it.next()) |n| if (n.*.node_type == .scroll) {
            out = @max(out, viewport.remote.offsets(n.*)[1]);
        };
        return out;
    }
};

/// How far a movement goes in each of its frames of 16 ms.
const Movement = struct { name: []const u8, frames: usize, by: *const fn (i: usize) f32 };

const movements = [_]Movement{
    .{ .name = "wheel, 2000 units/s", .frames = 60, .by = struct {
        fn by(_: usize) f32 {
            return 32;
        }
    }.by },
    .{ .name = "wheel, back", .frames = 60, .by = struct {
        fn by(_: usize) f32 {
            return -32;
        }
    }.by },
    .{ .name = "flick, 6000 units/s, slowing", .frames = 90, .by = struct {
        fn by(i: usize) f32 {
            return @round(96 * std.math.pow(f32, 0.95, @floatFromInt(i)));
        }
    }.by },
    .{ .name = "flick, 12000 units/s, slowing", .frames = 90, .by = struct {
        fn by(i: usize) f32 {
            return @round(192 * std.math.pow(f32, 0.95, @floatFromInt(i)));
        }
    }.by },
};

fn scrolling(slow: *Slow, m: Movement) !void {
    const b = slow.b;
    var wanted = slow.top();
    var behind: f32 = 0;
    var late: usize = 0;
    var bare: usize = 0;
    var bars: usize = 0;
    const before = slow.received;
    for (0..m.frames) |i| {
        const by = m.by(i);
        wanted = @max(0, wanted + by);
        try b.screen.scroll(0, by);
        try slow.send();
        // What is drawn for this frame.
        const gap = @abs(wanted - slow.top());
        behind = @max(behind, gap);
        if (gap > 0) late += 1;
        if (b.screen.placeholders > 0) bare += 1;
        bars = @max(bars, b.screen.placeholders);
        try slow.tick(16);
    }
    try slow.tick(2 * slow.delay + 50);
    if (slow.top() != wanted) return error.LostScroll;
    std.debug.print("    {s:<30} {d:>2} of {d} frames behind, at most {d:>4} units; {d:>2} with placeholders, at most {d:>2}; {d:>6} B from the app\n", .{ m.name, late, m.frames, behind, bare, bars, slow.received - before });
    try slow.tick(1000);
}

fn latency(gpa: Gpa) !void {
    std.debug.print("\n== A slow connection (simulated, processing not counted) ==\n", .{});
    for ([_]f64{ 20, 50, 100 }) |rtt| {
        const b = try Bench.create(gpa, false);
        defer b.destroy();
        var slow: Slow = .{ .b = b, .delay = rtt / 2 };
        defer {
            slow.up.queue.deinit(gpa);
            slow.down.queue.deinit(gpa);
        }

        // A viewer says how large it is, which also shows how far away the app is.
        b.screen.now = 0;
        try b.screen.environment(&b.up);
        try slow.send();
        try slow.tick(rtt + 10);

        // Typing, thirty letters a second: faster than the longer round trips.
        try slow.input(.{ .input = .{ .kind = .pointer_down, .x = 100, .y = 88, .buttons = 1 } });
        try slow.input(.{ .input = .{ .kind = .pointer_up, .x = 100, .y = 88 } });
        const focused = b.screen.viewer.core.focus_node != null and b.screen.viewer.core.editor != null;
        try slow.tick(500);
        const name = "abcdefgh";
        for (0..name.len) |i| {
            try slow.input(.{ .text = .{ .value = name[i..][0..1] } });
            // No answer from the app may put older text back.
            for (0..33) |_| {
                if (!std.mem.eql(u8, b.screen.viewer.core.editor.?.current.text, name[0 .. i + 1])) return error.LostText;
                if (i + 1 < name.len) try slow.tick(1);
            }
        }
        // The last tick above did not happen: no time has passed since the last key.
        const echo = try slow.until("Hello, abcdefgh");
        if (!std.mem.eql(u8, b.app.name.get(), name)) return error.LostText;

        // Hover: the viewer draws it. A tooltip is the app's.
        const settings = try b.at(.button, "Settings");
        try slow.input(.{ .input = .{ .kind = .pointer_move, .x = settings[0], .y = settings[1] } });
        const hover = b.screen.viewer.core.hover_node != null;
        var tip: f64 = 0;
        while (semantics.find((try b.screen.snapshot()).nodes, .tooltip, "Change the title") == null and tip < 5000) : (tip += 1) try slow.tick(1);

        // Pressing a button.
        const add = try b.at(.button, "Add");
        try slow.input(.{ .input = .{ .kind = .pointer_move, .x = add[0], .y = add[1] } });
        try slow.input(.{ .input = .{ .kind = .pointer_down, .x = add[0], .y = add[1], .buttons = 1 } });
        const pressed = b.screen.viewer.core.pressed_node != null;
        try slow.input(.{ .input = .{ .kind = .pointer_up, .x = add[0], .y = add[1] } });
        const counted = try slow.until("Count: 1");

        try slow.input(.{ .input = .{ .kind = .pointer_move, .x = 100, .y = 400 } });
        try slow.tick(200);
        std.debug.print("round trip {d:>3} ms: typed text 0 ms, what the app says about it {d} ms after the last key; hover look {s}, tooltip {d} ms; press look {s}, its result {d} ms\n", .{
            rtt, echo, if (hover and focused) "0 ms" else "none", tip, if (pressed) "0 ms" else "none", counted,
        });
        for (movements) |m| try scrolling(&slow, m);
    }
}
