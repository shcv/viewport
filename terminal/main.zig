//! `vp`: shows a thing (command.zig). This has the terminal, which is what it
//! shows if nothing is named, with the user's shell or another program in it.
//! `--picture FILE` first writes what it looks like once the program is quiet
//! for a while, and needs no window. `--action NAME` and `--type TEXT` before
//! the thing are done first in it.
const std = @import("std");
const vp = @import("viewport");
const App = @import("app.zig").App;
const FACE = @import("app.zig").FACE;
const BOLD = @import("app.zig").BOLD;
pub const c = @cImport({
    @cInclude("viewport_runtime.h");
});
const gpa = std.heap.c_allocator;

const Window = struct {
    host: vp.ui.Host,
    app: App,
    text: vp.shared_text.Table,
    arena: std.heap.ArenaAllocator = .init(gpa),
    /// The size of the bold font, as part of the other one's.
    bold: f32 = 0,
    fonts: ?*Fonts = null,
    zone: [128]u8 = undefined,

    fn faces(self: *Window, a: std.mem.Allocator) !vp.faces.Table {
        const fonts = self.text.fonts();
        const size = self.app.text_size;
        // Bold letters have to be as wide as the others. Fonts are otherwise
        // evened out by the height of their small letters.
        if (self.bold == 0) {
            self.bold = 1;
            const table = try self.faces(a);
            const stack = self.text.asTextStack();
            var width: [2]f32 = undefined;
            for (&width, [_][]const u8{ FACE, BOLD }) |*to, name| to.* = stack.measureLine("M" ** 16, .{ .size = size, .family = table.get(name).family }).width;
            if (width[1] > 0) self.bold = width[0] / width[1];
        }
        return .build(a, &.{
            // Layouts of programs name this one.
            .{ .name = "mono", .families = &.{if (self.fonts) |f| f.names[0] else FACE}, .size = 13 },
            .{ .name = FACE, .families = &.{if (self.fonts) |f| f.names[0] else FACE}, .size = size },
            .{ .name = BOLD, .families = &.{if (self.fonts) |f| f.names[1] else BOLD}, .size = size * self.bold },
        }, .{}, fonts);
    }

    fn update(self: *Window, view: *const c.VpView, e: *const c.VpEvent, out: *c.VpFrame) !bool {
        const host = &self.host;
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        if (self.fonts) |f| if (f.choose(&self.app.config)) {
            self.bold = 0;
        };
        var stack = self.text.asTextStack();
        var table = try self.faces(a);
        stack.faces = &table;
        const event = try host.read(.{ .kind = slice(e.kind), .text = slice(e.text), .x = e.x, .y = e.y, .target = e.target, .modifiers = e.modifiers, .a = e.a, .b = e.b, .dx = e.dx, .dy = e.dy, .zoom = e.zoom, .data = slice(e.data) });
        _ = self.app.read();
        host.keys.layers = &self.app.keymap;
        try self.app.listen(host);
        const clock: vp.ui.Clock = if (self.app.proxy == null) .{} else .{ .zone = vp.local_time.nameOf(&self.zone) orelse "", .offset = vp.local_time.minutesNow(), .twelve = self.app.config.twelve_hours };
        try host.begin(.{ .width = view.width, .height = view.height, .stack = &stack, .time = if (e.time > 0) e.time else null, .still = e.less_motion != 0, .main = if (e.command_key != 0) .command else .control, .clock = clock }, event);
        if (self.app.proxy) |p| try p.heard();
        while (try host.next()) |ui| {
            try self.app.build(ui);
            table = try self.faces(a);
        }
        try host.viewer.setDark(self.app.dark);
        if (!host.replayed) try self.app.draw(host, view.scale);
        const frame = try host.finish();
        try self.app.settle();
        out.same = @intFromBool(host.same);
        if (host.same) return host.handled;
        var shown = frame.*;
        shown.arena = a;
        out.scene = @bitCast(try shown.drawList(view.scale));
        const state = try host.state(a, frame);
        const data = host.files.data.items;
        out.state = .{ .ptr = state.ptr, .len = state.len };
        out.data = .{ .ptr = data.ptr, .len = data.len };
        frame.stack = null;
        return host.handled;
    }

    fn onEvent(user: ?*anyopaque, view: [*c]const c.VpView, event: [*c]const c.VpEvent, out: [*c]c.VpFrame) callconv(.c) i32 {
        const self: *Window = @ptrCast(@alignCast(user.?));
        const handled = self.update(view.?, event.?, out.?) catch |err| {
            std.log.err("{s}: {t}", .{ slice(event.*.kind), err });
            return -1;
        };
        return @intFromBool(handled);
    }
};

fn slice(b: c.VpBytes) []const u8 {
    return if (b.len == 0) "" else b.ptr[0..b.len];
}

/// Fonts from the system, by fontconfig. Those for other scripts are only
/// loaded once a program prints one of their characters.
const Fonts = struct {
    io: std.Io,
    text: *c.VpText,
    /// Groups of 128 characters that were looked for.
    asked: std.AutoHashMapUnmanaged(u21, void) = .empty,
    files: std.StringHashMapUnmanaged(void) = .empty,
    arena: std.heap.ArenaAllocator = .init(gpa),
    /// What the letters of the terminal are called, and what was asked for.
    names: [2][]const u8 = .{ FACE, BOLD },
    wanted: ?[2][]const u8 = null,

    /// Load the fonts that the settings name. Returns whether they changed.
    fn choose(f: *Fonts, config: *const @import("config.zig").Config) bool {
        const family = config.font_family orelse "monospace";
        const bold = config.font_family_bold orelse family;
        if (f.wanted) |old| if (std.mem.eql(u8, old[0], family) and std.mem.eql(u8, old[1], bold)) return false;
        f.load(family, bold) catch |err| std.log.warn("no font for terminals ({t})", .{err});
        return true;
    }

    fn load(f: *Fonts, family: []const u8, bold: []const u8) !void {
        const a = f.arena.allocator();
        f.wanted = .{ try a.dupe(u8, family), try a.dupe(u8, bold) };
        for ([_][]const u8{ family, bold }, [_][]const u8{ "", ":bold" }, &f.names) |of, weight, *to| {
            // What the pattern language would read as something else.
            const plain = try a.dupe(u8, of);
            for (plain) |*b| if (std.mem.indexOfScalar(u8, ":,-\\", b.*) != null) {
                b.* = ' ';
            };
            const name = try std.fmt.allocPrintSentinel(a, "terminal {s}{s}", .{ of, weight }, 0);
            f.add(name, try std.fmt.allocPrint(a, "{s}{s}", .{ plain, weight })) catch |err| {
                std.log.warn("no font \"{s}\" ({t})", .{ of, err });
                continue;
            };
            to.* = name;
        }
    }

    fn deinit(f: *Fonts) void {
        f.asked.deinit(gpa);
        f.files.deinit(gpa);
        f.arena.deinit();
    }

    fn add(f: *Fonts, name: [*:0]const u8, pattern: []const u8) !void {
        const found = try std.process.run(gpa, f.io, .{ .argv = &.{ "fc-match", "-f", "%{file}", pattern } });
        defer gpa.free(found.stdout);
        defer gpa.free(found.stderr);
        const key = try std.fmt.allocPrint(f.arena.allocator(), "{s}{s}", .{ if (name[0] == ' ') " " else name[0..std.mem.len(name)], found.stdout });
        if ((try f.files.getOrPut(gpa, key)).found_existing) return;
        const data = try std.Io.Dir.cwd().readFileAlloc(f.io, found.stdout, gpa, .limited(64 << 20));
        defer gpa.free(data);
        if (c.vp_text_add_font(f.text, name, data.ptr, data.len) != 0) return error.UnusableFont;
    }

    fn need(context: *anyopaque, letter: u21) void {
        const f: *Fonts = @ptrCast(@alignCast(context));
        if ((f.asked.getOrPut(gpa, letter >> 7) catch return).found_existing) return;
        var buffer: [64]u8 = undefined;
        // Some of these are in color, some not, and U+FE0F asks for the first.
        const pictures = letter >= 0x1F000 or (letter >= 0x2300 and letter < 0x2C00);
        if (pictures) {
            const pattern = std.fmt.bufPrint(&buffer, "emoji:charset={x}", .{letter}) catch return;
            f.add(" other", pattern) catch {};
        }
        if (letter >= 0x1F000 and letter < 0x1FB00) return;
        const pattern = std.fmt.bufPrint(&buffer, "monospace:charset={x}:color=false", .{letter}) catch return;
        f.add(" other", pattern) catch |err| std.log.warn("no font for U+{X:0>4} ({t})", .{ letter, err });
    }
};

fn wake() callconv(.c) void {
    c.vp_window_wake();
}

fn quiet() callconv(.c) void {}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, over: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

pub fn main(init: std.process.Init) !void {
    // Mesa's drivers print a warning about themselves at each start.
    const warning = "MESA_VK_IGNORE_CONFORMANCE_WARNING";
    if (std.c.getenv(warning) == null and setenv(warning, "true", 0) == 0) @import("pty.zig").unsaid = warning ++ "=";
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var args: std.ArrayList([]const u8) = .empty;
    var iterator = try init.minimal.args.iterateAllocator(arena.allocator());
    _ = iterator.next();
    var picture: ?[]const u8 = null;
    var smoke = false;
    var script: std.ArrayList([2][]const u8) = .empty;
    while (iterator.next()) |arg| {
        if (args.items.len == 0 and std.mem.eql(u8, arg, "--picture")) {
            picture = iterator.next() orelse return error.MissingFile;
        } else if (args.items.len == 0 and std.mem.eql(u8, arg, "--smoke")) {
            smoke = true;
        } else if (args.items.len == 0 and (std.mem.eql(u8, arg, "--action") or std.mem.eql(u8, arg, "--type") or std.mem.eql(u8, arg, "--key"))) {
            try script.append(arena.allocator(), .{ if (arg[2] == 'a') "action" else if (arg[2] == 'k') "key" else "text", iterator.next() orelse return error.MissingText });
        } else try args.append(arena.allocator(), arg);
    }
    const a = arena.allocator();
    const command = @import("command.zig");
    const what: command.Outcome = if (picture == null) try command.run(a, init.io, args.items, null) else picture: {
        const o = command.parse(a, args.items) catch std.process.exit(1);
        const thing = o.thing orelse break :picture .{ .terminal = &.{} };
        break :picture if (std.mem.eql(u8, thing, "terminal")) .{ .terminal = o.args } else .{ .window = args.items };
    };
    const program = switch (what) {
        .code => |code| std.process.exit(code),
        .terminal => |program| program,
        // The same again, in a terminal that has nothing else in it.
        .window => |all| try std.mem.concat(a, []const u8, &.{ &.{ try std.process.executablePathAlloc(init.io, a), "--full" }, all }),
    };
    args = .fromOwnedSlice(try a.dupe([]const u8, program));
    const home: []const u8 = if (std.c.getenv("HOME")) |h| std.mem.span(h) else "";
    const folder: []const u8 = if (std.c.getenv("XDG_CONFIG_HOME")) |d| std.mem.span(d) else try std.fmt.allocPrint(a, "{s}/.config", .{home});
    const file = if (std.c.getenv("VP_CONFIG")) |f| std.mem.span(f) else try std.fmt.allocPrint(a, "{s}/viewport/terminal.conf", .{folder});
    _ = @import("screen.zig").c.ghostty_sys_set(@import("screen.zig").c.GHOSTTY_SYS_OPT_DECODE_PNG, @ptrCast(&png));

    var table: c.VpTextTable = undefined;
    const text = c.vp_text_new(&table) orelse return error.NoText;
    defer c.vp_text_free(text);
    var fonts: Fonts = .{ .io = init.io, .text = text };
    defer fonts.deinit();
    var window: Window = .{
        .host = try .init(gpa),
        .app = try .init(gpa, init.io, args.items, file, if (picture == null) &wake else &quiet),
        .fonts = &fonts,
        .text = @as(*const vp.shared_text.Table, @ptrCast(@alignCast(&table))).*,
    };
    defer window.arena.deinit();
    defer window.host.deinit();
    defer window.app.deinit();
    const app = &window.app;
    app.fonts = .{ .context = &fonts, .need = &Fonts.need };
    @import("guests.zig").sweep(init.io);
    app.marks = @import("shell.zig").install(a, init.io) catch null;
    if (args.items.len == 0) {
        const shell: []const u8 = if (std.c.getenv("SHELL")) |s| std.mem.span(s) else "/bin/sh";
        if (app.config.command) |line| {
            if (std.mem.indexOfScalar(u8, line, ' ') != null) try args.appendSlice(a, &.{ "/bin/sh", "-c", try std.fmt.allocPrint(a, "exec {s}", .{line}) }) else try args.append(a, try a.dupe(u8, line));
        } else try args.append(a, shell);
        app.command = args.items;
    }
    app.open(.tab) catch |err| {
        std.log.err("{s}: {t}", .{ args.items[0], err });
        return error.NoProgram;
    };
    if (picture) |to| return paint(init.io, &window, to, script.items);
    const settings: c.VpWindow = .{ .title = "Terminal", .width = 900, .height = 600, .frame_limit = if (smoke) 3 else 0 };
    if (c.vp_window_run(&settings, Window.onEvent, &window) < 0) {
        std.log.err("{s}", .{c.vp_runtime_error()});
        return error.NoWindow;
    }
}

/// For pictures in terminals.
fn png(_: ?*anyopaque, allocator: ?*const anyopaque, data: [*]const u8, len: usize, out: *@import("screen.zig").c.GhosttySysImage) callconv(.c) bool {
    const g = @import("screen.zig").c;
    const pixels = c.vp_decode_png(data, len, &out.width, &out.height);
    if (pixels == null) return false;
    defer c.vp_free(pixels);
    const size = @as(usize, out.width) * out.height * 4;
    const own = g.ghostty_alloc(@ptrCast(@alignCast(allocator)), size);
    if (own == null) return false;
    @memcpy(own[0..size], pixels[0..size]);
    out.data = own;
    out.data_len = size;
    return true;
}

fn paint(io: std.Io, window: *Window, file: []const u8, script: []const [2][]const u8) !void {
    const view: c.VpView = .{ .width = 900, .height = 600, .scale = 1 };
    const device = c.vp_device_new(900, 600, c.VP_AUTO) orelse return error.NoGraphics;
    defer c.vp_device_free(device);
    var out: c.VpFrame = undefined;
    var event = std.mem.zeroes(c.VpEvent);
    event.kind = .{ .ptr = "layout", .len = 6 };
    for (0..10) |_| {
        if (window.app.tabs.items.len == 0) return error.ProgramEnded;
        _ = try window.update(&view, &event, &out);
        try io.sleep(.fromMilliseconds(100), .awake);
    }
    for (script) |step| {
        var e = std.mem.zeroes(c.VpEvent);
        e.kind = .{ .ptr = step[0].ptr, .len = step[0].len };
        e.text = .{ .ptr = step[1].ptr, .len = step[1].len };
        _ = try window.update(&view, &e, &out);
        for (0..3) |_| {
            _ = try window.update(&view, &event, &out);
            try io.sleep(.fromMilliseconds(100), .awake);
        }
    }
    if (window.app.tabs.items.len == 0) return error.ProgramEnded;
    _ = try window.update(&view, &event, &out);
    if (c.vp_device_render(device, &out.scene) < 0) return error.NotDrawn;
    const pixels = try gpa.alloc(u8, 900 * 600 * 4);
    defer gpa.free(pixels);
    if (c.vp_device_read(device, pixels.ptr, pixels.len) < 0) return error.NotRead;
    const encoded = try vp.png.encodePng(gpa, 900, 600, pixels);
    defer gpa.free(encoded);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = encoded });
}

// ── Tests ─────────────────────────────────────────────────────────────

const t = std.testing;

/// A window without a window.
const Bench = struct {
    window: Window,
    text: *c.VpText,
    view: c.VpView = .{ .width = 600, .height = 300, .scale = 1 },
    out: c.VpFrame = undefined,
    time: f64 = 0,

    fn init(b: *Bench, command: []const []const u8) !void {
        var table: c.VpTextTable = undefined;
        b.* = .{ .text = c.vp_text_new(&table).?, .window = .{
            .host = try .init(gpa),
            .app = try .init(gpa, t.io, command, null, &quiet),
            .text = @as(*const vp.shared_text.Table, @ptrCast(@alignCast(&table))).*,
        } };
        try b.window.app.open(.tab);
        try b.send(.{ .kind = "layout" });
    }

    fn deinit(b: *Bench) void {
        b.window.app.deinit();
        b.window.host.deinit();
        b.window.arena.deinit();
        c.vp_text_free(b.text);
    }

    fn send(b: *Bench, m: vp.ui.Message) !void {
        var e = std.mem.zeroes(c.VpEvent);
        e.kind = .{ .ptr = m.kind.ptr, .len = m.kind.len };
        e.text = .{ .ptr = m.text.ptr, .len = m.text.len };
        e.data = .{ .ptr = m.data.ptr, .len = m.data.len };
        e.x = m.x;
        e.y = m.y;
        e.a = m.a;
        e.b = m.b;
        e.dy = m.dy;
        e.modifiers = m.modifiers;
        e.target = m.target;
        e.time = b.time;
        _ = try b.window.update(&b.view, &e, &b.out);
    }

    fn key(b: *Bench, name: []const u8, text: []const u8, modifiers: u32) !void {
        try b.send(.{ .kind = "key", .text = name, .data = text, .a = if (name.len == 1) std.ascii.toLower(name[0]) else 0, .modifiers = modifiers });
    }

    fn say(b: *Bench, text: []const u8) !void {
        for (text) |*letter| if (letter.* == '\n') try b.key("Enter", "", 0) else try b.key(letter[0..1], letter[0..1], 0);
    }

    /// Until this is on the screen.
    fn wait(b: *Bench, wanted: []const u8) !void {
        var shown: []const u8 = "";
        for (0..300) |_| {
            try b.send(.{ .kind = "layout" });
            const app = &b.window.app;
            if (app.tabs.items.len > 0) {
                shown = try app.active().screen.words(b.window.arena.allocator());
                if (std.mem.indexOf(u8, shown, wanted) != null) return;
            }
            try t.io.sleep(.fromMilliseconds(10), .awake);
        }
        std.debug.print("\n\"{s}\" is not in:\n{s}\n", .{ wanted, shown });
        return error.NeverShown;
    }

    /// Whether an element has exactly this text.
    fn shows(b: *Bench, text: []const u8) bool {
        var it = b.window.host.frame.?.tree.node_index.valueIterator();
        while (it.next()) |n| if (n.*.props.content) |own| if (std.mem.eql(u8, own, text)) return true;
        return false;
    }

    /// Until an element has this text.
    fn until(b: *Bench, text: []const u8) !void {
        for (0..300) |_| {
            try b.send(.{ .kind = "layout" });
            if (b.shows(text)) return;
            try t.io.sleep(.fromMilliseconds(10), .awake);
        }
        b.missed(text);
        return error.NeverShown;
    }

    fn missed(b: *Bench, text: []const u8) void {
        std.debug.print("\nno \"{s}\" among:\n", .{text});
        var it = b.window.host.frame.?.tree.node_index.valueIterator();
        while (it.next()) |n| if (n.*.props.content) |own| std.debug.print("  {s}\n", .{own});
        // Or else what the terminal says.
        const app = &b.window.app;
        if (app.tabs.items.len > 0) std.debug.print("{s}\n", .{app.active().screen.words(b.window.arena.allocator()) catch ""});
    }

    /// Until an element has a text that starts or ends so. The module may be
    /// slow in a debug build.
    fn starting(b: *Bench, text: []const u8) !void {
        return b.part(text, std.mem.startsWith);
    }

    fn ending(b: *Bench, text: []const u8) !void {
        return b.part(text, std.mem.endsWith);
    }

    fn part(b: *Bench, text: []const u8, comptime fits: fn (type, []const u8, []const u8) bool) !void {
        for (0..1200) |_| {
            try b.send(.{ .kind = "layout" });
            var it = b.window.host.frame.?.tree.node_index.valueIterator();
            while (it.next()) |n| if (n.*.props.content) |own| if (fits(u8, own, text)) return;
            try t.io.sleep(.fromMilliseconds(10), .awake);
        }
        b.missed(text);
        return error.NeverShown;
    }

    /// The control with this name.
    fn click(b: *Bench, name: []const u8) !void {
        // Where it stays: an app may still be on its way to that.
        var at: vp.types.ComputedLayout = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
        var same: u32 = 0;
        for (0..300) |_| {
            try b.send(.{ .kind = "layout" });
            const all = try b.window.host.frame.?.snapshot();
            const now = for (all.nodes) |n| {
                if (std.mem.eql(u8, n.name, name)) break n.bounds;
            } else null;
            same = if (now != null and std.meta.eql(now.?, at)) same + 1 else 0;
            if (same == 4) break;
            if (now) |new| at = new;
            try t.io.sleep(.fromMilliseconds(5), .awake);
        } else {
            b.missed(name);
            return error.NotFound;
        }
        const x = at.x + at.width / 2;
        const y = at.y + at.height / 2;
        try b.send(.{ .kind = "move", .x = x, .y = y });
        try b.send(.{ .kind = "down", .x = x, .y = y, .a = 1 });
        try b.send(.{ .kind = "up", .x = x, .y = y });
    }

    fn copied(b: *Bench) []const u8 {
        return b.window.host.files.data.items;
    }

    /// The host was asked for this, with these data.
    fn told(b: *Bench, what: []const u8, data: []const u8) !void {
        const files = &b.window.host.files;
        for (files.requests.items) |r| if (std.mem.eql(u8, @tagName(r.what), what)) {
            if (std.mem.indexOf(u8, files.data.items, data) != null) return;
        };
        std.debug.print("\nno {s} of \"{s}\" among {d}, with \"{s}\"\n", .{ what, data, files.requests.items.len, files.data.items });
        return error.NotAsked;
    }

    /// Until the shell runs a program. Keys before that are for the shell.
    fn guest(b: *Bench) !void {
        for (0..300) |_| {
            if (b.window.app.active().pty.guest() != null) return;
            try t.io.sleep(.fromMilliseconds(10), .awake);
        }
        return error.NoGuest;
    }

    fn act(b: *Bench, name: []const u8) !void {
        try b.send(.{ .kind = "action", .text = name });
    }

    /// The middle of a cell of the active terminal.
    fn cell(b: *Bench, x: f32, y: f32) [2]f32 {
        const app = &b.window.app;
        const at = app.active().bounds;
        return .{ at.x + 6 + (x + 0.5) * app.cell[0], at.y + 6 + (y + 0.5) * app.cell[1] };
    }
};

test "typing, tabs, copying and pasting" {
    const M = vp.types.Modifiers;
    var b: Bench = undefined;
    try b.init(&.{ "sh", "-c", "PS1='> ' exec sh -i" });
    defer b.deinit();
    const app = &b.window.app;
    try b.wait(">");
    try b.say("echo one$((1+1))three; stty size\n");
    try b.wait("one2three");
    // It knows its size, and the new one after a change.
    const size = app.active().size;
    var words: [32]u8 = undefined;
    try b.wait(try std.fmt.bufPrint(&words, "{d} {d}", .{ size.rows, size.cols }));
    b.view.width = 400;
    try b.send(.{ .kind = "layout" });
    try t.expect(app.active().size.cols < size.cols);
    // Two clicks on "one2three", wherever it is now.
    const y = for (app.active().screen.rows.items, 0..) |row, i| {
        if (row.runs.items.len > 0 and std.mem.eql(u8, row.runs.items[0].text, "one2three")) break 6 + app.cell[1] * (@as(f32, @floatFromInt(i)) + 0.5);
    } else return error.NotFound;
    try b.send(.{ .kind = "down", .x = 20, .y = y, .a = 2 });
    try b.send(.{ .kind = "up", .x = 20, .y = y });
    try b.key("C", "", M.control | M.shift);
    try t.expectEqualStrings("one2three", b.copied());
    // Control and a letter go to the program. The shell gives a new line.
    try b.say("cat\n");
    try b.guest();
    try b.key("d", "", M.control);
    try b.say("echo bac\nk\n");
    try b.wait("bac");
    // One line is pasted at once. More need a yes.
    try b.send(.{ .kind = "paste", .text = "echo pas$((1+1))ted" });
    try b.key("Enter", "", 0);
    try b.wait("pas2ted");
    app.active().screen.feed("\x1b[?2004l");
    try b.send(.{ .kind = "paste", .text = "echo a\necho b" });
    try t.expect(app.active().paste != null);
    try b.key("Escape", "", 0);
    try t.expectEqual(null, app.active().paste);

    try b.key("T", "", M.control | M.shift);
    try t.expectEqual(2, app.tabs.items.len);
    try b.wait(">");
    try b.say("echo sec$((1+1))nd\n");
    try b.wait("sec2nd");
    try b.key("Tab", "", M.control);
    try t.expectEqual(0, app.current);
    try b.wait("pas2ted");
    try b.key("Tab", "", M.control);
    // The end of a program ends its tab.
    try b.say("exit\n");
    for (0..300) |_| {
        if (app.tabs.items.len == 1) break;
        try b.send(.{ .kind = "layout" });
        try t.io.sleep(.fromMilliseconds(10), .awake);
    }
    try t.expectEqual(1, app.tabs.items.len);
}

test "splits" {
    const M = vp.types.Modifiers;
    var b: Bench = undefined;
    try b.init(&.{ "sh", "-c", "PS1='>' exec sh -i" });
    defer b.deinit();
    const app = &b.window.app;
    const first = app.active();
    const whole = first.size;
    try b.key("O", "", M.control | M.shift);
    const second = app.active();
    try t.expect(second != first);
    try b.key("D", "", M.control | M.shift);
    try b.send(.{ .kind = "layout" });
    const third = app.active();
    try t.expectEqual(3, app.panes.items.len);
    try t.expectEqual(1, app.tabs.items.len);
    try t.expect(first.size.cols < whole.cols and first.size.rows == whole.rows);
    try t.expect(third.size.rows < whole.rows and third.bounds.y > second.bounds.y);
    // What is typed goes to one of them.
    try b.say("echo th$((1+2))rd\n");
    try b.wait("th3rd");
    try t.expect(std.mem.indexOf(u8, try first.screen.words(b.window.arena.allocator()), "th") == null);
    try b.key("ArrowLeft", "", M.control | M.alt);
    try t.expectEqual(first, app.active());
    try b.say("echo fi$((1+2))st\n");
    try b.wait("fi3st");
    try b.key("ArrowRight", "", M.control | M.alt);
    try b.key("ArrowDown", "", M.control | M.alt);
    try t.expectEqual(third, app.active());
    // A click chooses too.
    try b.send(.{ .kind = "down", .x = second.bounds.x + 20, .y = second.bounds.y + 20, .a = 1 });
    try b.send(.{ .kind = "up", .x = second.bounds.x + 20, .y = second.bounds.y + 20 });
    try t.expectEqual(second, app.active());
    try b.key("W", "", M.control | M.shift);
    try t.expectEqual(third, app.active());
    try b.send(.{ .kind = "layout" });
    try t.expectEqual(whole.rows, third.size.rows);
    try b.key("W", "", M.control | M.shift);
    try b.send(.{ .kind = "layout" });
    try t.expectEqual(first, app.active());
    try t.expectEqual(whole, first.size);
}

test "much output neither blocks nor gets lost" {
    var b: Bench = undefined;
    try b.init(&.{ "sh", "-c", "seq 1 400000; echo the end; sleep 60" });
    defer b.deinit();
    try b.wait("400000\nthe end");
}

test "links, by the pointer and by letters" {
    const M = vp.types.Modifiers;
    var b: Bench = undefined;
    try b.init(&.{ "sh", "-c", "echo 'go to https://example.org/x or file:///etc/x'; echo now; sleep 60" });
    defer b.deinit();
    const app = &b.window.app;
    try b.wait("now");
    const on = b.cell(10, 0);
    try b.send(.{ .kind = "move", .x = on[0], .y = on[1] });
    try b.send(.{ .kind = "key", .text = "Control", .modifiers = M.control });
    try b.send(.{ .kind = "layout" });
    try t.expectEqualStrings("https://example.org/x", app.active().link.?.address);
    try b.send(.{ .kind = "down", .x = on[0], .y = on[1], .a = 1, .modifiers = M.control });
    try b.send(.{ .kind = "up", .x = on[0], .y = on[1], .modifiers = M.control });
    try b.told("link", "https://example.org/x");
    // One that could start something needs a yes.
    const other = b.cell(32, 0);
    try b.send(.{ .kind = "move", .x = other[0], .y = other[1], .modifiers = M.control });
    try b.send(.{ .kind = "down", .x = other[0], .y = other[1], .a = 1, .modifiers = M.control });
    try b.send(.{ .kind = "up", .x = other[0], .y = other[1], .modifiers = M.control });
    try t.expectEqualStrings("file:///etc/x", app.dialog.?.link);
    try b.key("Escape", "", 0);
    try t.expect(app.dialog == null);
    try b.key("E", "", M.control | M.shift);
    try t.expectEqual(2, app.active().hints.?.links.len);
    try b.key("a", "a", 0);
    try b.told("link", "https://example.org/x");
    try t.expect(app.active().hints == null);
}

test "searching, and the scroll bar" {
    const M = vp.types.Modifiers;
    var b: Bench = undefined;
    try b.init(&.{ "sh", "-c", "seq 1 500; echo end; sleep 60" });
    defer b.deinit();
    const app = &b.window.app;
    try b.wait("500\nend");
    const pane = app.active();
    try b.key("F", "", M.control | M.shift);
    try b.send(.{ .kind = "layout" });
    try b.send(.{ .kind = "text", .text = "77" });
    // 77, 177, 277, 377, 477
    try b.wait("477");
    try t.expectEqual(5, pane.screen.found().count);
    try b.key("Enter", "", 0);
    try t.expectEqual(1, pane.screen.found().at.?);
    try b.wait("377");
    try b.key("Enter", "", M.shift);
    try t.expectEqual(0, pane.screen.found().at.?);
    try b.key("Escape", "", 0);
    try t.expect(!pane.searching);
    try b.send(.{ .kind = "layout" });
    try t.expectEqual(pane.node, b.window.host.viewer.core.focus_node.?);

    try b.act("scroll_to_bottom");
    const right = pane.bounds.x + pane.bounds.width - 4;
    const low = pane.bounds.y + pane.bounds.height - 5;
    try b.send(.{ .kind = "down", .x = right, .y = low, .a = 1 });
    try b.send(.{ .kind = "move", .x = right, .y = pane.bounds.y });
    try b.send(.{ .kind = "layout" });
    try t.expectEqual(0, pane.screen.place().offset);
    try b.send(.{ .kind = "up", .x = right, .y = pane.bounds.y });
    try b.send(.{ .kind = "layout" });
    try b.wait("1\n2\n3");
    try t.expectEqual(pane.node, b.window.host.viewer.core.focus_node.?);
    // A drag past the edge goes on by itself.
    const at = b.cell(1, 1);
    try b.send(.{ .kind = "down", .x = at[0], .y = at[1], .a = 1 });
    try b.send(.{ .kind = "move", .x = at[0], .y = pane.bounds.y + pane.bounds.height + 30 });
    for (0..5) |_| try b.send(.{ .kind = "layout" });
    try t.expect(pane.screen.place().offset >= 5);
    try b.send(.{ .kind = "up", .x = at[0], .y = pane.bounds.y + pane.bounds.height + 30 });
    try b.told("select", "\n3\n4\n5");
}

test "what programs ask for, and closing" {
    const M = vp.types.Modifiers;
    var b: Bench = undefined;
    try b.init(&.{ "sh", "-c", "PS1='> ' exec sh -i" });
    defer b.deinit();
    const app = &b.window.app;
    try b.wait(">");
    const first = app.active();
    // "hi" for the clipboard.
    first.screen.feed("\x1b]52;c;aGk=\x07");
    try b.send(.{ .kind = "layout" });
    try t.expectEqualStrings("hi", first.clip.?);
    try b.key("Escape", "", 0);
    try t.expectEqual(null, first.clip);
    try t.expectEqualStrings("", b.copied());
    first.screen.clipboard = .allow;
    first.screen.feed("\x1b]52;c;aGk=\x07");
    try b.send(.{ .kind = "layout" });
    try b.told("copy", "hi");
    // Told only while the user is elsewhere.
    first.screen.feed("\x1b]9;done\x07");
    try b.send(.{ .kind = "layout" });
    try t.expectEqual(0, b.window.host.files.requests.items.len);
    try b.send(.{ .kind = "layout" });
    first.screen.feed("\x1b[?1004h");
    try b.send(.{ .kind = "inactive" });
    first.screen.feed("\x1b]9;done\x07\x07");
    try b.send(.{ .kind = "layout" });
    try b.told("notify", "done");
    try b.told("attention", "");
    try b.send(.{ .kind = "active" });
    first.screen.feed("\x1b[?1004l");

    // A new tab begins in the same folder, and says what runs in it.
    try b.key("c", "", M.control);
    try b.say("cd /usr/bin\n");
    try b.say("echo fol$((1+1))der\n");
    try b.wait("fol2der");
    try b.key("T", "", M.control | M.shift);
    try b.wait(">");
    try b.say("pwd; exec sleep 60\n");
    try b.wait("\n/usr/bin");
    try t.expect(app.active() != first);
    // This one is the shell itself by now, so it just closes. The other has a guest.
    try b.act("close_tab");
    try t.expectEqual(1, app.tabs.items.len);
    try b.say("sleep 60\n");
    try b.guest();
    try b.key("W", "", M.control | M.shift);
    try t.expect(app.dialog.? == .close);
    try b.key("Escape", "", 0);
    try t.expectEqual(1, app.tabs.items.len);
    try b.send(.{ .kind = "layout" });
    try b.send(.{ .kind = "close" });
    try t.expect(app.dialog.? == .close);
    try b.key("Tab", "", 0);
    try b.key("Enter", "", 0);
    try t.expectEqual(0, app.tabs.items.len);
    try b.told("close", "");
}

test "tabs are named and moved, and commands are found by typing" {
    const M = vp.types.Modifiers;
    var b: Bench = undefined;
    try b.init(&.{ "sleep", "60" });
    defer b.deinit();
    const app = &b.window.app;
    try b.key("P", "", M.control | M.shift);
    try b.send(.{ .kind = "layout" });
    try b.send(.{ .kind = "text", .text = "tab ne" });
    try b.key("ArrowDown", "", 0);
    try b.key("ArrowUp", "", 0);
    try b.key("Enter", "", 0);
    try t.expectEqual(2, app.tabs.items.len);
    try b.key("T", "", M.control | M.shift | M.alt);
    try b.send(.{ .kind = "layout" });
    try b.send(.{ .kind = "text", .text = "logs" });
    try b.key("Enter", "", 0);
    try t.expectEqualStrings("logs", app.tabs.items[1].name.?);
    try b.send(.{ .kind = "layout" });
    try t.expectEqualStrings("logs", b.window.host.titled.items);
    const id = app.tabs.items[1].id;
    // The key with "," on it.
    try b.send(.{ .kind = "key", .text = "<", .a = ',', .modifiers = M.control | M.shift });
    try t.expectEqual(id, app.tabs.items[0].id);
    try t.expectEqual(0, app.current);
    // Dragged to the right end.
    const f = &b.window.host.frame.?;
    const from = f.bounds(app.tabs.items[0].node).?;
    const to = f.bounds(app.tabs.items[1].node).?;
    try b.send(.{ .kind = "down", .x = from.x + 5, .y = from.y + 5, .a = 1 });
    try b.send(.{ .kind = "move", .x = to.x + to.width - 3, .y = from.y + 5 });
    try b.send(.{ .kind = "up", .x = to.x + to.width - 3, .y = from.y + 5 });
    try t.expectEqual(id, app.tabs.items[1].id);
    // The middle button closes, and splits get even.
    try b.send(.{ .kind = "layout" });
    const first = b.window.host.frame.?.bounds(app.tabs.items[0].node).?;
    try b.send(.{ .kind = "button", .x = first.x + 5, .y = first.y + 5, .a = 2, .b = 1 });
    try t.expectEqual(1, app.tabs.items.len);
    try t.expectEqual(id, app.tabs.items[0].id);
    try b.act("new_split:right");
    try b.act("new_split:right");
    try b.act("equalize_splits");
    try b.send(.{ .kind = "layout" });
    for (app.panes.items) |p| try t.expectApproxEqAbs(app.panes.items[0].bounds.width, p.bounds.width, 6);
    const wide = app.active().bounds.width;
    try b.act("resize_split:left");
    try b.send(.{ .kind = "layout" });
    try t.expect(app.active().bounds.width > wide);
    try b.act("toggle_split_zoom");
    try b.send(.{ .kind = "layout" });
    try t.expectEqual(b.view.width, app.active().bounds.width);
}

test "shells tell where commands begin" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // Not with the settings of whoever runs this.
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".zshrc", .data = "PS1='%# '\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".bashrc", .data = "PS1='$ '\n" });
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", arena.allocator());
    for ([_][*:0]const u8{ "HOME", "ZDOTDIR", "XDG_CACHE_HOME" }) |name| _ = setenv(name, home, 1);
    defer _ = setenv("XDG_CACHE_HOME", "target/test-cache", 1);
    const dir = try @import("shell.zig").install(arena.allocator(), t.io);
    for ([_][]const u8{ "zsh", "bash" }) |name| {
        const found = std.process.run(gpa, t.io, .{ .argv = &.{ "sh", "-c", "command -v \"$1\"", "sh", name } }) catch continue;
        defer gpa.free(found.stdout);
        defer gpa.free(found.stderr);
        if (found.stdout.len == 0) continue;
        var b: Bench = undefined;
        const command = [_][]const u8{std.mem.trim(u8, found.stdout, "\n")};
        try b.init(&command);
        defer b.deinit();
        const app = &b.window.app;
        app.marks = dir;
        try b.act("new_tab");
        const s = app.active().screen;
        // Slow ones have a prompt after a while. What is typed waits.
        try b.say("echo aa$((1+1))bb; echo cc\n");
        try b.wait("aa2bb");
        const out = for (0..300) |_| {
            try b.send(.{ .kind = "layout" });
            if (try s.output(b.window.arena.allocator(), false)) |v| if (s.began == null) break v;
            try t.io.sleep(.fromMilliseconds(10), .awake);
        } else return error.NoMarks;
        try t.expectEqualStrings("aa2bb\ncc", std.mem.trim(u8, out, "\n"));
    }
}

test "an idle terminal rests" {
    var b: Bench = undefined;
    try b.init(&.{ "sh", "-c", "echo ready; sleep 60" });
    defer b.deinit();
    try b.wait("ready");
    const host = &b.window.host;
    b.time = 1000;
    try b.send(.{ .kind = "active" });
    try b.send(.{ .kind = "layout" });
    var frames: usize = 0;
    while (host.wait()) |after| : (frames += 1) {
        if (frames == 100) return error.NeverRests;
        b.time += after;
        try b.send(.{ .kind = "frame" });
    }
    // It blinked for a while.
    try t.expect(frames > 10 and b.time > 10_000);
}

test {
    _ = @import("diff.zig");
    _ = @import("package.zig");
    _ = @import("grants.zig");
    _ = @import("broker.zig");
    _ = @import("show.zig");
    _ = @import("command.zig");
    _ = @import("kinds.zig");
    _ = @import("raw.zig");
    _ = @import("sheet.zig");
    _ = @import("offers.zig");
    _ = @import("engine.zig");
}

test "data that programs show" {
    var b: Bench = undefined;
    try b.init(&.{ "sh", "-c", "PS1='> ' exec sh -i" });
    defer b.deinit();
    b.view.height = 500;
    const app = &b.window.app;
    const screen = app.active().screen;
    try b.wait(">");
    // The terminal says which one it is.
    try b.say("[ \"$VIEWPORT_TTY\" = \"$(tty)\" ] && echo sa$((1+1))me\n");
    try b.wait("sa2me");

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const marks = vp.marks;
    try marks.write(&out.writer, .{ .format = .csv, .name = "towns", .bytes = "town,people\nUlm,126\nBonn,335\nKiel,247\n" }, "NOT SHOWN");
    screen.feed("\r\nbefore");
    screen.feed(out.written());
    screen.feed("after\r\n");
    try b.send(.{ .kind = "layout" });
    try b.send(.{ .kind = "layout" });
    const a = b.window.arena.allocator();
    // Its text is there, for whoever cannot see the view.
    const words = try screen.words(a);
    try t.expect(std.mem.indexOf(u8, words, "Bonn") != null and std.mem.indexOf(u8, words, "NOT") == null);
    const seen = try screen.results.seen(screen, a);
    try t.expectEqual(1, seen.len);
    const result = seen[0].result;
    try t.expectEqual(result.widths.len, seen[0].end - seen[0].first);
    try t.expectEqualStrings("towns", result.name);
    try t.expectEqual(3, result.shows.table.data.all.rows.len);

    // A click on a title sorts, and what is typed after it is for the shell.
    const at = b.cell(8, @as(f32, @floatFromInt(seen[0].first)));
    try b.send(.{ .kind = "down", .x = at[0], .y = at[1] + 4, .a = 1 });
    try b.send(.{ .kind = "up", .x = at[0], .y = at[1] + 4 });
    try t.expectEqual(1, result.shows.table.view.sort.?.field);
    try b.say("echo ty$((1+1))ped\n");
    try b.wait("ty2ped");
    try t.expectEqual(1, result.shows.table.view.sort.?.field);

    // Nothing of ours in what is copied or sent to a pager.
    const all = (try screen.everything(a)).?;
    try t.expect(std.mem.indexOf(u8, all, "x-result") == null and std.mem.indexOf(u8, all, "Bonn") != null);
    for (try screen.addresses(a)) |l| try t.expect(std.mem.indexOf(u8, l.address, "x-result") == null);
    // A narrow window breaks its lines, and it is still one.
    b.view.width = 140;
    try b.send(.{ .kind = "layout" });
    try b.send(.{ .kind = "layout" });
    try t.expectEqual(1, (try screen.results.seen(screen, a)).len);
    b.view.width = 600;
    try b.send(.{ .kind = "layout" });
    // A program cannot make a line that is one of these.
    screen.feed("\x1b]8;;x-result:0000000000000000/1/0\x1b\\fake\x1b]8;;\x1b\\\r\n");
    try b.send(.{ .kind = "layout" });
    try t.expectEqual(1, (try screen.results.seen(screen, a)).len);
    // Cleared, it is gone.
    screen.feed("\x1b[H\x1b[2J\x1b[3J");
    try b.send(.{ .kind = "layout" });
    try t.expectEqual(0, (try screen.results.seen(screen, a)).len);
    // Out of an editor's way, and what is damaged is text.
    screen.feed("\x1b[?1049h");
    screen.feed(out.written());
    try b.send(.{ .kind = "layout" });
    try t.expect(std.mem.indexOf(u8, try screen.words(a), "NOT SHOWN") != null);
    screen.feed("\x1b[?1049l");
    screen.feed("\x1b_vp;show;type=json;e30x\x1b\\damaged\x1b_vp;end\x1b\\");
    try b.send(.{ .kind = "layout" });
    try t.expect(std.mem.indexOf(u8, try screen.words(a), "damaged") != null);
    screen.feed("\x1b_vp;ask\x1b\\");
    try t.expectEqualStrings("\x1b_vp;1\x1b\\", screen.out.items);
}

test "a result that grows, and one that is replaced" {
    var b: Bench = undefined;
    try b.init(&.{ "sh", "-c", "PS1='> ' exec sh -i" });
    defer b.deinit();
    b.view.height = 500;
    const screen = b.window.app.active().screen;
    try b.wait(">");
    try b.send(.{ .kind = "layout" });
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    const marks = vp.marks;
    try w.writeAll("\r\n");
    try marks.write(w, .{ .format = .csv, .live = "a1", .lines = 10, .bytes = "n,at\n1,x\n" }, "");
    screen.feed(out.written());
    try b.send(.{ .kind = "layout" });
    try b.send(.{ .kind = "layout" });
    const a = b.window.arena.allocator();
    const result = (try screen.results.seen(screen, a))[0].result;
    // There is room for what is to come.
    try t.expectEqual(10, result.widths.len);

    // More than has room, so the last are the ones on screen.
    out.clearRetainingCapacity();
    for (2..41) |n| {
        var line: [32]u8 = undefined;
        try marks.change(w, .add, .{ .format = .csv, .live = "a1", .bytes = try std.fmt.bufPrint(&line, "n,at\n{d},x\n", .{n}) });
    }
    // Another one that nobody has.
    try marks.change(w, .add, .{ .format = .csv, .live = "a2", .bytes = "n,at\n99,x\n" });
    screen.feed(out.written());
    for (0..3) |_| try b.send(.{ .kind = "layout" });
    try t.expectEqual(40, result.shows.table.data.all.rows.len);
    try t.expect(b.shows("40") and !b.shows("2"));
    // Someone who scrolled away stays there.
    const at = b.cell(6, @as(f32, @floatFromInt((try screen.results.seen(screen, a))[0].first)) + 6);
    try b.send(.{ .kind = "move", .x = at[0], .y = at[1] });
    try b.send(.{ .kind = "scroll", .y = -5000 });
    for (0..30) |_| try b.send(.{ .kind = "layout" });
    out.clearRetainingCapacity();
    try marks.change(w, .add, .{ .format = .csv, .live = "a1", .bytes = "n,at\n41,x\n" });
    screen.feed(out.written());
    for (0..3) |_| try b.send(.{ .kind = "layout" });
    try t.expect(b.shows("2") and !b.shows("41"));

    // At its end the wheel is for the terminal, which then keeps it.
    screen.feed("\r\n" ** 40);
    b.time += 1000;
    for (0..3) |_| try b.send(.{ .kind = "layout" });
    try b.send(.{ .kind = "scroll", .y = -10000 });
    try b.send(.{ .kind = "layout" });
    const back = try screen.results.seen(screen, a);
    try t.expectEqual(1, back.len);
    const there = b.cell(6, @as(f32, @floatFromInt(back[0].first)) + 6);
    try b.send(.{ .kind = "move", .x = there[0], .y = there[1] });
    b.time += 100;
    try b.send(.{ .kind = "scroll", .y = 5000 });
    try b.send(.{ .kind = "layout" });
    try t.expectEqual(0, (try screen.results.seen(screen, a)).len);
    b.time += 1000;
    try b.send(.{ .kind = "scroll", .y = -10000 });
    try b.send(.{ .kind = "layout" });
    try t.expect(b.shows("2"));

    out.clearRetainingCapacity();
    try marks.change(w, .set, .{ .format = .json, .live = "a1", .bytes = "[{\"other\":7}]" });
    screen.feed(out.written());
    for (0..3) |_| try b.send(.{ .kind = "layout" });
    try t.expect(b.shows("other") and b.shows("7") and !b.shows("2"));
    try t.expectEqual(1, screen.results.all.items.len);
}

test "filtering a result, while the shell goes on" {
    var b: Bench = undefined;
    try b.init(&.{ "sh", "-c", "PS1='> ' exec sh -i" });
    defer b.deinit();
    b.view.height = 500;
    const app = &b.window.app;
    const screen = app.active().screen;
    try b.wait(">");
    try b.send(.{ .kind = "layout" });
    screen.feed("\r\n\x1b_vp;show;type=csv;");
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try text.writer.writeAll("name,n\n");
    for (0..30) |i| try text.writer.print("row{d},{d}\n", .{ i, i });
    var coded: std.Io.Writer.Allocating = .init(gpa);
    defer coded.deinit();
    try std.base64.standard.Encoder.encodeWriter(&coded.writer, text.written());
    screen.feed(coded.written());
    screen.feed("\x1b\\\x1b_vp;end\x1b\\");
    try b.send(.{ .kind = "layout" });
    try b.send(.{ .kind = "layout" });
    const a = b.window.arena.allocator();
    const seen = (try screen.results.seen(screen, a))[0];
    const at = b.cell(6, @as(f32, @floatFromInt(seen.first)));
    try b.send(.{ .kind = "down", .x = at[0], .y = at[1] + 6, .a = 1 });
    try b.send(.{ .kind = "up", .x = at[0], .y = at[1] + 6 });
    try b.send(.{ .kind = "ime", .text = "row2" });
    try b.send(.{ .kind = "layout" });
    try t.expectEqualStrings("row2", seen.result.shows.table.view.query.items);
    try t.expectEqual(11, seen.result.shows.table.view.order.?.len);
    // Escape empties the field, and then goes back to the shell.
    try b.send(.{ .kind = "key", .text = "Escape" });
    try b.send(.{ .kind = "key", .text = "Escape" });
    try b.send(.{ .kind = "layout" });
    try t.expectEqualStrings("", seen.result.shows.table.view.query.items);
    try b.say("echo go$((1+1))on\n");
    try b.wait("go2on");
}

/// An app for the tests, in a process of its own.
const Visitor = struct {
    count: u32 = 0,
    name: []const u8 = "",
    done: bool = false,

    fn build(ctx: *anyopaque, ui: *vp.ui.Ui) void {
        const self: *Visitor = @ptrCast(@alignCast(ctx));
        const w = vp.widgets;
        if (w.button(ui, "add", .{ .label = "Add" })) self.count += 1;
        if (ui.shortcut("Mod+K")) self.count += 100;
        if (w.field(ui, "name", .{ .name = "Name", .value = self.name })) |v| self.name = gpa.dupe(u8, v) catch "";
        if (w.button(ui, "leave", .{ .label = "Leave" })) self.done = true;
        _ = w.text(ui, std.fmt.allocPrint(ui.arena, "{d}:{s}", .{ self.count, self.name }) catch "");
    }

    /// As a program in the terminal of `b` would.
    fn start(b: *Bench) !std.Thread {
        const path = b.window.app.active().door.?.shared.path;
        return .spawn(.{}, live, .{try vp.transport.Conn.connect(path)});
    }

    fn live(from: vp.transport.Conn) void {
        var conn = from;
        defer conn.close();
        var self: Visitor = .{};
        vp.connected.run(gpa, &conn, &self.done, &self, build) catch |err| std.debug.print("visitor: {t}\n", .{err});
    }
};

test "an app in place of the lines" {
    const M = vp.types.Modifiers;
    var b: Bench = undefined;
    try b.init(&.{ "sh", "-c", "echo $VIEWPORT; PS1='> ' exec sh -i" });
    defer b.deinit();
    try b.wait("unix://");
    try b.wait(">");
    const app = &b.window.app;
    const thread = try Visitor.start(&b);
    try b.until("0:");
    try b.click("Add");
    try b.until("1:");
    // Keys are the app's, but not those of the terminal.
    try b.key("k", "", M.control);
    try b.until("101:");
    try b.click("Name");
    try b.send(.{ .kind = "text", .text = "Ada" });
    try b.until("101:Ada");
    try b.key("O", "", M.control | M.shift);
    try t.expectEqual(2, app.panes.items.len);
    try b.send(.{ .kind = "layout" });
    try b.wait(">");
    try b.say("echo one$((1+1))\n");
    try b.wait("one2");
    try b.until("101:Ada");
    // Back to it, by the pointer and by keys.
    try b.click("Add");
    try b.until("102:Ada");
    try t.expect(app.active().guest() != null);
    try b.key("ArrowRight", "", M.control | M.alt);
    try t.expect(app.active().guest() == null);
    try b.key("ArrowLeft", "", M.control | M.alt);
    try b.key("k", "", M.control);
    try b.until("202:Ada");
    // The lines are still there.
    try b.key("B", "", M.control | M.shift);
    try b.wait("unix://");
    try b.say("echo two$((1+1))\n");
    try b.wait("two2");
    try b.key("B", "", M.control | M.shift);
    try b.until("202:Ada");
    try b.click("Leave");
    thread.join();
    for (0..300) |_| {
        try b.send(.{ .kind = "layout" });
        if (app.active().guests.items.len == 0) break;
        try t.io.sleep(.fromMilliseconds(5), .awake);
    } else return error.NeverLeft;
    try b.say("echo three$((1+1))\n");
    try b.wait("three2");
}

/// `vp` in the terminal of a bench, as the user would start it.
const Running = struct {
    arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator),
    thread: std.Thread = undefined,
    code: ?u8 = null,

    fn start(r: *Running, b: *Bench, args: []const []const u8) !void {
        const path = b.window.app.active().door.?.shared.path;
        r.thread = try .spawn(.{}, run, .{ r, args, try vp.transport.Conn.connect(path) });
    }

    fn run(r: *Running, args: []const []const u8, conn: vp.transport.Conn) void {
        const out = @import("command.zig").run(r.arena.allocator(), t.io, args, conn) catch |err| {
            std.debug.print("vp: {t}\n", .{err});
            return;
        };
        r.code = if (out == .code) out.code else null;
    }

    fn end(r: *Running, b: *Bench, code: u8) !void {
        r.thread.join();
        defer r.arena.deinit();
        try t.expectEqual(code, r.code);
        for (0..300) |_| {
            try b.send(.{ .kind = "layout" });
            if (b.window.app.active().guests.items.len == 0) return;
            try t.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.NeverLeft;
    }
};

test "an app that is loaded, asked about, used, and changed" {
    const package = @import("package.zig");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const base = try a.dupeZ(u8, buffer[0..try tmp.dir.realPath(t.io, &buffer)]);
    _ = setenv("XDG_DATA_HOME", base, 1);
    try tmp.dir.createDirPath(t.io, "mine");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "mine/journal.txt", .data = "a line of mine\n" });
    const plain = try cwd.readFileAlloc(t.io, "target/modules/journal.plain.wasm", a, .unlimited);
    const about = try cwd.readFileAlloc(t.io, "examples/journal/app.json", a, .unlimited);
    const packed_one = try package.pack(a, plain, about);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "journal.wasm", .data = packed_one });
    const file = try std.fmt.allocPrint(a, "{s}/journal.wasm", .{base});

    var b: Bench = undefined;
    try b.init(&.{ "sh", "-c", "PS1='> ' exec sh -i" });
    defer b.deinit();
    b.view.width = 1000;
    b.view.height = 900;
    try b.wait(">");
    var r: Running = .{};
    try r.start(&b, &.{file});
    try b.until("Run Journal?");
    try t.expect(b.shows("Nobody signed it"));
    // A press that was on its way when the question came up does not count.
    try b.click("Run");
    try b.send(.{ .kind = "layout" });
    try t.expect(b.shows("Run Journal?"));
    try t.io.sleep(.fromMilliseconds(600), .awake);
    try b.click("Run");
    try b.until("Get a line");
    // The usual: a folder of its own, and no camera.
    try b.click("A line for today");
    try b.send(.{ .kind = "text", .text = "first" });
    try b.key("Enter", "", 0);
    try b.ending(" first");
    try b.click("Mirror");
    try b.until("It has no camera.");
    try b.until("Permissions: it wants more");
    const id = std.fmt.bytesToHex(package.identity(&try package.read(a, packed_one, ""), try std.fmt.allocPrint(a, "file:{s}", .{file}))[0..16].*, .lower);
    const kept = try std.fmt.allocPrint(a, "viewport/apps/{s}/data/journal/journal.txt", .{id});
    try t.expect(std.mem.endsWith(u8, try tmp.dir.readFileAlloc(t.io, kept, a, .unlimited), " first\n"));

    // Give it a color for the camera while it runs.
    try b.click("Permissions: it wants more");
    try b.until("What it may have");
    try b.click("What mirror gets");
    try b.until("A color");
    try b.click("A color");
    try b.click("Apply");
    try b.until("Permissions");
    try b.click("Mirror");
    for (0..300) |_| {
        try b.send(.{ .kind = "layout" });
        const all = try b.window.host.frame.?.snapshot();
        const found = for (all.nodes) |n| {
            if (std.mem.eql(u8, n.name, "Mirror") and n.bounds.width == 260) break true;
        } else false;
        if (found) break;
        try t.io.sleep(.fromMilliseconds(10), .awake);
    } else return error.NoPicture;
    try b.click("Close");
    try r.end(&b, 0);

    // It is remembered, so there is no question. A flag counts for this time.
    const mine = try std.fmt.allocPrint(a, "{s}/mine", .{base});
    r = .{};
    try r.start(&b, &.{ "--dir", mine, file });
    try b.until("a line of mine");
    try b.click("A line for today");
    try b.send(.{ .kind = "text", .text = "second" });
    try b.key("Enter", "", 0);
    try b.until("This line is not kept: the folder is only to read, or there is none.");
    try t.expectEqualStrings("a line of mine\n", try tmp.dir.readFileAlloc(t.io, "mine/journal.txt", a, .unlimited));
    try b.click("Close");
    try r.end(&b, 0);

    // The file is another one now, and nobody signed either. So it asks.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "journal.wasm", .data = try package.pack(a, plain, try std.mem.replaceOwned(u8, a, about, "1.0", "1.1")) });
    r = .{};
    try r.start(&b, &.{file});
    try b.until("Run Journal?");
    try b.click("Cancel");
    try r.end(&b, 1);
}

/// Until there is an element with this name.
fn named(b: *Bench, name: []const u8) !vp.ComputedLayout {
    for (0..1000) |_| {
        try b.send(.{ .kind = "layout" });
        const all = try b.window.host.frame.?.snapshot();
        for (all.nodes) |n| if (std.mem.eql(u8, n.name, name)) return n.bounds;
        try t.io.sleep(.fromMilliseconds(10), .awake);
    }
    b.missed(name);
    return error.NeverShown;
}

/// Three pages with nothing on them.
const PAGES = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R 4 0 R 5 0 R]/Count 3/MediaBox[0 0 300 400]>>endobj\n" ++
    "3 0 obj<</Type/Page/Parent 2 0 R>>endobj\n4 0 obj<</Type/Page/Parent 2 0 R>>endobj\n5 0 obj<</Type/Page/Parent 2 0 R>>endobj\ntrailer<</Root 1 0 R/Size 6>>\n%%EOF\n";

test "files that apps show, among the lines and in place of them" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const base = try a.dupeZ(u8, buffer[0..try tmp.dir.realPath(t.io, &buffer)]);
    for ([_][*:0]const u8{ "XDG_DATA_HOME", "XDG_CONFIG_HOME" }) |name| _ = setenv(name, base, 1);
    const pixels = try a.alloc(u8, 60 * 40 * 4);
    for (pixels, 0..) |*p, i| p.* = @truncate(i *% 2654435761 >> 13);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "p.png", .data = try vp.png.encodePng(a, 60, 40, pixels) });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "d.pdf", .data = PAGES });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "d.csv", .data = "town,people\nUlm,126\n" });

    var b: Bench = undefined;
    try b.init(&.{ "sh", "-c", "PS1='> ' exec sh -i" });
    defer b.deinit();
    b.view.width = 800;
    b.view.height = 500;
    const app = &b.window.app;
    const screen = app.active().screen;
    try b.wait(">");
    try b.say(try std.fmt.allocPrint(a, "cd {s}; vp=$OLDPWD/target/debug/vp\n", .{base}));
    // Not even a program that knows of any of this.
    try b.say("cat p.png; echo ne$((1+1))xt\n");
    try b.wait("ne2xt");
    const box = try named(&b, ", 60 by 40");
    try t.expect(box.width == 60 and box.height == 40);
    const words = try screen.words(a);
    try t.expect(std.mem.indexOf(u8, words, "image/png, 60 by 40") != null and std.mem.indexOf(u8, words, "IHDR") == null);
    // What is typed is still for the shell.
    try b.say("$vp p.png; $vp d.csv\n");
    _ = try named(&b, "p.png, 60 by 40");
    try b.until("Ulm");
    try b.say("$vp d.pdf --page 3\n");
    _ = try named(&b, "Page 1 of 3");
    try t.expectEqual(4, screen.results.all.items.len);
    // Cleared, they are gone, and what is only the start of one is text.
    try b.say("clear; head -c 20 p.png; echo pa$((1+1))rt\n");
    try b.wait("pa2rt");
    for (screen.results.all.items) |r| try t.expect(std.mem.indexOf(u8, r.name, "part") == null);
    try t.expectEqual(4, screen.results.all.items.len);
    // Whoever reads it gets words.
    try b.say("$vp p.png | cat\n");
    try b.wait("p.png: image/png, 60 by 40, ");

    // By its name, and with arguments. Nobody is asked.
    var r: Running = .{};
    try r.start(&b, &.{ "pdf", try std.fmt.allocPrint(a, "{s}/d.pdf", .{base}), "--page", "3" });
    _ = try named(&b, "Page 3 of 3");
    try t.expect(b.shows("PDF"));
    try b.click("Close");
    try r.end(&b, 0);
    r = .{};
    try r.start(&b, &.{ "--full", try std.fmt.allocPrint(a, "{s}/p.png", .{base}) });
    _ = try named(&b, "p.png, 60 by 40");
    try b.click("Close");
    try r.end(&b, 0);

    // One with as many pixels as cameras have, which is a long message.
    const large = try a.alloc(u8, 2200 * 1600 * 4);
    @memset(large, 200);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "large.png", .data = try vp.png.encodePng(a, 2200, 1600, large) });
    r = .{};
    try r.start(&b, &.{ "--full", try std.fmt.allocPrint(a, "{s}/large.png", .{base}) });
    _ = try named(&b, "large.png, 2200 by 1600");
    try b.click("Close");
    try r.end(&b, 0);

    // The user's choice counts. This app is no viewer, so there is none.
    try tmp.dir.createDirPath(t.io, "viewport");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "viewport/vp.conf", .data = "# mine\nopen = image/* nothing\n" });
    app.viewers.forget();
    try b.say("clear; $vp p.png\n");
    try b.wait("this terminal has no app that shows image/png");
}

test "an app that does what it should not" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const base = try a.dupeZ(u8, buffer[0..try tmp.dir.realPath(t.io, &buffer)]);
    _ = setenv("XDG_DATA_HOME", base, 1);
    const module = try std.Io.Dir.cwd().readFileAlloc(t.io, "target/modules/bad.wasm", a, .unlimited);
    const at = std.mem.indexOf(u8, module, "do: ?").? + 4;
    var b: Bench = undefined;
    try b.init(&.{ "sh", "-c", "PS1='> ' exec sh -i" });
    defer b.deinit();
    try b.wait(">");
    // The interpreter alone, and code for this computer.
    try std.Io.Dir.cwd().copyFile("target/debug/vp-module", tmp.dir, "vp-module", t.io, .{});
    _ = setenv("VP_MODULE", try std.fmt.allocPrintSentinel(a, "{s}/vp-module", .{base}, 0), 1);
    defer _ = unsetenv("VP_MODULE");
    for (0..2) |round| {
        if (round == 1) _ = unsetenv("VP_MODULE");
        for ([_][2][]const u8{
            .{ "l", "Because it worked for too long without a pause." },
            .{ "o", "Because it failed: sent what it does not have." },
            .{ "a", "Because it asked for something in a way that cannot be read." },
            .{ "v", "Because it sent a page that cannot be shown (BadFrame)." },
            .{ "m", "Because it failed: " },
            .{ "e", "Because it failed: sent something unknown." },
        }) |case| {
            module[at] = case[0][0];
            try tmp.dir.writeFile(t.io, .{ .sub_path = "bad.wasm", .data = module });
            var r: Running = .{};
            // It wants nothing, so it runs at once.
            try r.start(&b, &.{try std.fmt.allocPrint(a, "{s}/bad.wasm", .{base})});
            try b.starting(case[1]);
            // The terminal and the bar work as before.
            try b.click("Close");
            try r.end(&b, 1);
        }
    }
}

test "an app that a program in the terminal offers" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const base = try a.dupeZ(u8, buffer[0..try tmp.dir.realPath(t.io, &buffer)]);
    for ([_][*:0]const u8{ "XDG_DATA_HOME", "XDG_CACHE_HOME" }) |name| _ = setenv(name, base, 1);
    defer _ = setenv("XDG_CACHE_HOME", "target/test-cache", 1);
    const bin = try a.dupeZ(u8, buffer[0..try std.Io.Dir.cwd().realPathFile(t.io, "target/debug/vp", &buffer)]);
    _ = setenv("VP", bin, 1);
    // What looks like an offer, but comes from a file.
    var fake: std.Io.Writer.Allocating = .init(a);
    try vp.marks.writeApp(&fake.writer, .{ .op = .offer, .id = "a1", .hash = "00" ** 32, .size = 8 });
    try vp.marks.writeApp(&fake.writer, .{ .op = .part, .key = "a1", .bytes = "\x00asm\x01\x00\x00\x00" });
    try vp.marks.writeApp(&fake.writer, .{ .op = .start, .key = "a1" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "fake", .data = fake.written() });

    var b: Bench = undefined;
    try b.init(&.{ "sh", "-c", "PS1='> ' exec sh -i" });
    defer b.deinit();
    b.view.width = 1000;
    const app = &b.window.app;
    try b.wait(">");
    try b.say(try std.fmt.allocPrint(a, "cat {s}/fake; sleep 0.1; echo is$((1+1))\n", .{base}));
    try b.wait("is2");
    try t.expect(app.active().offer.tube == null and app.active().guests.items.len == 0);
    // The answer to it lies on the line of the shell.
    try b.key("U", "", vp.types.Modifiers.control);

    for (0..2) |round| {
        try b.say("target/debug/viewport-monitor\n");
        // It only wants the program, so it runs at once.
        try b.starting("Processors: ");
        try b.starting("from the program viewport-monito");
        try b.click("Four times a second");
        try t.io.sleep(.fromMilliseconds(300), .awake);
        try b.starting("Memory: ");
        if (round == 0) {
            try b.click("Close");
        } else {
            // The program is stopped, and the app goes with it.
            _ = std.c.kill(app.active().pty.guest().?, .INT);
        }
        for (0..300) |_| {
            try b.send(.{ .kind = "layout" });
            if (app.active().guests.items.len == 0 and app.active().offer.state == .none) break;
            try t.io.sleep(.fromMilliseconds(10), .awake);
        } else return error.NeverLeft;
        // The shell has the terminal again, as it was before.
        try b.say(try std.fmt.allocPrint(a, "echo back$(({d}+1))\n", .{round}));
        try b.wait(try std.fmt.allocPrint(a, "back{d}", .{round + 1}));
    }
    // It came once and was kept.
    var dir = try tmp.dir.openDir(t.io, "viewport/offered", .{ .iterate = true });
    defer dir.close(t.io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(t.io)) |_| n += 1;
    try t.expectEqual(1, n);

    // One that is gone without a word, while something else has the terminal.
    // What the app says then must not be typed there.
    try b.say("sh -c 'target/debug/viewport-monitor & sleep 2; kill -9 $!; echo $((2+2))gone; cat'\n");
    try b.starting("Processors: ");
    for (0..1200) |_| {
        try b.send(.{ .kind = "layout" });
        if (app.active().offer.state == .none and app.active().guests.items.len == 0) break;
        try t.io.sleep(.fromMilliseconds(10), .awake);
    } else return error.NeverLeft;
    try b.wait("4gone");
    const words = try app.active().screen.words(a);
    try t.expect(std.mem.indexOf(u8, words[std.mem.indexOf(u8, words, "4gone").?..], "vp;") == null);
    try b.key("C", "", vp.types.Modifiers.control);

    // In a terminal that does not say it can show apps, it is text.
    try b.say("VIEWPORT_TTY= target/debug/viewport-monitor\n");
    try b.wait(" processors, ");
}
