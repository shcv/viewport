//! A terminal. `vp` runs the user's shell and `vp PROGRAM ...` another program.
//! `--picture FILE` first writes what it looks like once the program is quiet
//! for half a second, and needs no window.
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
            .{ .name = FACE, .families = &.{FACE}, .size = size },
            .{ .name = BOLD, .families = &.{BOLD}, .size = size * self.bold },
        }, .{}, fonts);
    }

    fn update(self: *Window, view: *const c.VpView, e: *const c.VpEvent, out: *c.VpFrame) !bool {
        const host = &self.host;
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        var stack = self.text.asTextStack();
        var table = try self.faces(a);
        stack.faces = &table;
        const event = try host.read(.{ .kind = slice(e.kind), .text = slice(e.text), .x = e.x, .y = e.y, .target = e.target, .modifiers = e.modifiers, .a = e.a, .b = e.b, .dx = e.dx, .dy = e.dy, .zoom = e.zoom, .data = slice(e.data) });
        _ = self.app.read();
        try host.begin(.{ .width = view.width, .height = view.height, .stack = &stack, .time = if (e.time > 0) e.time else null, .still = e.less_motion != 0, .main = if (e.command_key != 0) .command else .control }, event);
        while (try host.next()) |ui| {
            try self.app.build(ui);
            table = try self.faces(a);
        }
        try host.viewer.setDark(self.app.dark);
        if (!host.replayed) try self.app.draw(host, view.scale);
        const frame = try host.finish();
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
        // Color pictures are not drawn as text.
        const pattern = std.fmt.bufPrint(&buffer, "monospace:charset={x}:color=false", .{letter}) catch return;
        f.add(" other", pattern) catch |err| std.log.warn("no font for U+{X:0>4} ({t})", .{ letter, err });
    }
};

fn wake() callconv(.c) void {
    c.vp_window_wake();
}

fn quiet() callconv(.c) void {}

pub fn main(init: std.process.Init) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var args: std.ArrayList([]const u8) = .empty;
    var iterator = try init.minimal.args.iterateAllocator(arena.allocator());
    _ = iterator.next();
    var picture: ?[]const u8 = null;
    var smoke = false;
    while (iterator.next()) |arg| {
        if (args.items.len == 0 and std.mem.eql(u8, arg, "--picture")) {
            picture = iterator.next() orelse return error.MissingFile;
        } else if (args.items.len == 0 and std.mem.eql(u8, arg, "--smoke")) {
            smoke = true;
        } else try args.append(arena.allocator(), arg);
    }
    const shell: []const u8 = if (std.c.getenv("SHELL")) |s| std.mem.span(s) else "/bin/sh";
    if (args.items.len == 0) try args.append(arena.allocator(), shell);

    var table: c.VpTextTable = undefined;
    const text = c.vp_text_new(&table) orelse return error.NoText;
    defer c.vp_text_free(text);
    var fonts: Fonts = .{ .io = init.io, .text = text };
    defer fonts.deinit();
    fonts.add(FACE, "monospace") catch |err| std.log.warn("no font for terminals ({t})", .{err});
    fonts.add(BOLD, "monospace:bold") catch |err| std.log.warn("no bold font for terminals ({t})", .{err});
    var window: Window = .{
        .host = try .init(gpa),
        .app = .{ .gpa = gpa, .command = args.items, .wake = if (picture == null) &wake else &quiet, .fonts = .{ .context = &fonts, .need = &Fonts.need } },
        .text = @as(*const vp.shared_text.Table, @ptrCast(@alignCast(&table))).*,
    };
    defer window.arena.deinit();
    defer window.host.deinit();
    defer window.app.deinit();
    window.app.open(.tab) catch |err| {
        std.log.err("{s}: {t}", .{ args.items[0], err });
        return error.NoProgram;
    };
    if (picture) |file| return paint(init.io, &window, file);
    const settings: c.VpWindow = .{ .title = "Terminal", .width = 900, .height = 600, .frame_limit = if (smoke) 3 else 0 };
    if (c.vp_window_run(&settings, Window.onEvent, &window) < 0) {
        std.log.err("{s}", .{c.vp_runtime_error()});
        return error.NoWindow;
    }
}

fn paint(io: std.Io, window: *Window, file: []const u8) !void {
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
    if (window.app.tabs.items.len == 0) return error.ProgramEnded;
    _ = try window.update(&view, &event, &out);
    if (c.vp_device_render(device, &out.scene) < 0) return error.NotDrawn;
    const pixels = try gpa.alloc(u8, 900 * 600 * 4);
    defer gpa.free(pixels);
    if (c.vp_device_read(device, pixels.ptr, pixels.len) < 0) return error.NotRead;
    const png = try vp.png.encodePng(gpa, 900, 600, pixels);
    defer gpa.free(png);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = png });
}

// ── Tests ─────────────────────────────────────────────────────────────

const t = std.testing;

/// A window without a window.
const Bench = struct {
    window: Window,
    text: *c.VpText,
    view: c.VpView = .{ .width = 600, .height = 300, .scale = 1 },
    out: c.VpFrame = undefined,

    fn init(b: *Bench, command: []const []const u8) !void {
        var table: c.VpTextTable = undefined;
        b.* = .{ .text = c.vp_text_new(&table).?, .window = .{
            .host = try .init(gpa),
            .app = .{ .gpa = gpa, .command = command, .wake = &quiet },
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
        e.modifiers = m.modifiers;
        e.target = m.target;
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

    fn copied(b: *Bench) []const u8 {
        return b.window.host.files.data.items;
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
    try b.key("E", "", M.control | M.shift);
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
