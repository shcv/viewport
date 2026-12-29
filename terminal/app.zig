//! The terminal's window: a tab for each program, which can be split. What is
//! around the programs is made of Viewport's usual components.
const std = @import("std");
const vp = @import("viewport");
const Pty = @import("pty.zig").Pty;
const screens = @import("screen.zig");
const actions = @import("actions.zig");
const config_mod = @import("config.zig");
const links = @import("links.zig");
const shell = @import("shell.zig");
const draw_mod = @import("draw.zig");
const Action = actions.Action;
const Config = config_mod.Config;
const guests = @import("guests.zig");
const Guest = guests.Guest;
const Screen = screens.Screen;
const Ui = vp.ui.Ui;
const Node = vp.ui.Node;
const w = vp.widgets;
const forms = vp.forms;
const Rect = vp.ComputedLayout;
const Mod = vp.types.Modifiers;
const Token = vp.slots.TokenSlot;

const WHEEL_ROW = 20;
pub const FACE = "terminal";
pub const BOLD = "terminal bold";

/// The cursor blinks this often, and no longer than this without a key.
const BLINK = 600;
const BLINKING = 15_000;

/// Letters on links, for those to type them.
pub const Hints = struct {
    arena: std.heap.ArenaAllocator,
    links: []const screens.Link,
    /// How many letters each has, and what was typed of them.
    length: u8,
    typed: u8 = 0,
    first: u8 = 0,
    copy: bool,

    const LETTERS = "asdfghjklqwertyuiopzxcvbnm";

    pub fn name(h: *const Hints, i: usize) [2]u8 {
        return if (h.length == 1) .{ LETTERS[i], 0 } else .{ LETTERS[i / LETTERS.len], LETTERS[i % LETTERS.len] };
    }
};

/// One program and its screen.
pub const Pane = struct {
    id: u64,
    gpa: std.mem.Allocator,
    pty: Pty,
    screen: *Screen,
    size: Pty.Size,
    /// A paste of several lines, which waits for the user.
    paste: ?[]const u8 = null,
    held: bool = false,
    /// When the wheel last turned here, and not in something above the lines.
    turned: ?f64 = null,
    /// Where the pointer was last, in cells.
    at: ?[2]u16 = null,
    node: u32 = 0,
    /// Where it is in the window.
    bounds: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    /// It gets what is typed, and the program was told so.
    used: bool = true,
    told: bool = false,
    /// The last key, and whether the cursor shows since.
    touched: ?f64 = null,
    lit: bool = true,
    /// The pointer hides while the user types.
    typing: ?[2]f32 = null,
    /// Under the pointer, while Control is held. In this frame's memory.
    link: ?screens.Link = null,
    /// The user pressed on it.
    opening: ?[]const u8 = null,
    hints: ?Hints = null,
    searching: bool = false,
    /// A result of it has the keys.
    inside: bool = false,
    /// Rows under results, from the first to before the last.
    covered: std.ArrayList([2]u16) = .empty,
    query: std.ArrayList(u8) = .empty,
    /// Go to the first match once there is one.
    jump: bool = false,
    bar: ?enum { thin, wide } = null,
    /// Where the scroll bar was when it was grabbed.
    grabbed: ?f32 = null,
    /// Text for the clipboard, which waits for the user.
    clip: ?[]const u8 = null,
    pictures: std.ArrayList(Picture) = .empty,
    /// The next free slot, of all programs.
    slots: *u32,
    /// Where its programs can connect with an interface of their own. Not every
    /// system has a place for that.
    door: ?guests.Door = null,
    /// Those that did. The last one shows.
    guests: std.ArrayList(*Guest) = .empty,
    /// An app that its program offers.
    offer: @import("offers.zig").Offer = .{},
    /// The user wants to see the lines and not the app.
    lines: bool = false,

    /// What shows in place of the lines.
    pub fn guest(p: *const Pane) ?*Guest {
        if (p.lines) return null;
        const g = p.guests.getLastOrNull() orelse return null;
        return if (g.ready()) g else null;
    }

    pub const Picture = struct { id: u32, source: [4]u32, slot: u32, generation: ?u64, seen: bool = true };

    pub fn covers(p: *const Pane, y: usize) bool {
        return for (p.covered.items) |r| {
            if (y >= r[0] and y < r[1]) break true;
        } else false;
    }

    fn title(p: *const Pane) ?[]const u8 {
        const v = p.screen.title();
        return if (v.len > 0 and std.unicode.utf8ValidateSlice(v)) v else null;
    }

    pub fn send(p: *Pane) void {
        const out = &p.screen.out;
        if (out.items.len > 0) p.pty.write(out.items);
        out.clearRetainingCapacity();
    }

    /// The program is in the middle of changing the screen.
    /// The wheel is still turning.
    fn turning(p: *const Pane, ui: *const Ui) bool {
        return if (ui.time()) |now| if (p.turned) |at| now - at < 300 else false else false;
    }

    pub fn waits(p: *const Pane, most: f64) bool {
        const since = p.screen.holding orelse return false;
        return screens.clock() - since < most;
    }

    pub fn unhint(p: *Pane) void {
        if (p.hints) |*h| h.arena.deinit();
        p.hints = null;
    }

    /// Where the handle of the scroll bar is, and how long.
    pub fn thumb(p: *const Pane, height: f32) [2]f32 {
        const place = p.screen.place();
        const total: f32 = @floatFromInt(@max(1, place.total));
        const long = @min(height, @max(24, height * @as(f32, @floatFromInt(place.len)) / total));
        const free = @max(1, total - @as(f32, @floatFromInt(place.len)));
        return .{ (height - long) * @min(1, @as(f32, @floatFromInt(place.offset)) / free), long };
    }

    fn theme(p: *Pane, dark: *const config_mod.Theme) void {
        p.screen.paint(dark) catch {};
        p.send();
    }
};

const Part = union(enum) {
    pane: *Pane,
    split: *Split,

    fn first(p: Part) *Pane {
        return switch (p) {
            .pane => |pane| pane,
            .split => |s| s.parts[0].first(),
        };
    }

    /// The place of this pane.
    fn find(p: *Part, pane: *const Pane) ?*Part {
        switch (p.*) {
            .pane => |own| return if (own == pane) p else null,
            .split => |s| return s.parts[0].find(pane) orelse s.parts[1].find(pane),
        }
    }

    /// Take a pane away and give its space to its neighbor, which is returned.
    fn remove(p: *Part, gpa: std.mem.Allocator, pane: *const Pane) ?*Pane {
        const s = switch (p.*) {
            .pane => return null,
            .split => |s| s,
        };
        for (&s.parts, 0..) |*part, i| {
            if (part.* == .pane and part.pane == pane) {
                p.* = s.parts[1 - i];
                gpa.destroy(s);
                return p.first();
            }
            if (part.remove(gpa, pane)) |near| return near;
        }
        return null;
    }
};

/// Turn toward even sizes: each terminal in a row gets as much.
fn even(p: Part, stacked: ?bool) f32 {
    const s = switch (p) {
        .pane => return 1,
        .split => |s| s,
    };
    const a = even(s.parts[0], s.stacked);
    const b = even(s.parts[1], s.stacked);
    s.percent = 100 * a / (a + b);
    return if (stacked == s.stacked) a + b else 1;
}

/// Move the closest divider that goes this way. Returns whether it is in here.
fn nudge(p: Part, pane: *const Pane, stacked: bool, by: f32) enum { absent, here, done } {
    const s = switch (p) {
        .pane => |own| return if (own == pane) .here else .absent,
        .split => |s| s,
    };
    for (s.parts) |each| switch (nudge(each, pane, stacked, by)) {
        .absent => {},
        .done => return .done,
        .here => {
            if (s.stacked != stacked) return .here;
            s.percent = std.math.clamp(s.percent + by, 10, 90);
            return .done;
        },
    };
    return .absent;
}

const Split = struct { id: u64, parts: [2]Part, percent: f32 = 50, stacked: bool };

const Tab = struct {
    id: u64,
    root: Part,
    active: *Pane,
    zoomed: bool = false,
    /// Given by the user.
    name: ?[]const u8 = null,
    /// Something in it wants the user.
    marked: bool = false,
    node: u32 = 0,
};

/// What the whole window waits for.
const Dialog = union(enum) {
    commands,
    rename,
    /// These have programs that would end.
    close: enum { terminal, tab, window },
    /// Of a kind that can start any program. Owned.
    link: []const u8,
};

pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// All programs, in every tab.
    panes: std.ArrayList(*Pane) = .empty,
    tabs: std.ArrayList(Tab) = .empty,
    current: usize = 0,
    next_id: u64 = 1,
    /// Above those that a proxy gives out.
    next_slot: u32 = 1 << 20,
    /// Shows the apps of programs. There once there is one.
    proxy: ?*vp.proxy.Proxy = null,
    /// Pictures of programs that are gone.
    left: std.ArrayList(u32) = .empty,
    /// What shows files among the lines.
    viewers: @import("viewers.zig").Viewers,
    command: []const []const u8,
    wake: *const fn () callconv(.c) void,
    /// Asked for a font with this character, before it is first drawn.
    fonts: ?struct { context: *anyopaque, need: *const fn (*anyopaque, u21) void } = null,
    config: Config,
    /// Of what is in `config`.
    arena: *std.heap.ArenaAllocator,
    /// Read again on request.
    file: ?[]const u8 = null,
    keymap: [1][]const vp.ui.keys.Binding = .{&.{}},
    /// Where shells find what tells about prompts.
    marks: ?[]const u8 = null,
    dark: bool = true,
    text_size: f32 = 14,
    /// Which gets the keyboard once this is built.
    focus: enum { none, pane, field } = .pane,
    /// Done for this frame. An event can build it several times, and the focus
    /// only moves after the last one.
    asked: bool = false,
    /// What went wrong, for the user to see. Owned.
    problem: ?[]const u8 = null,
    dialog: ?Dialog = null,
    /// What is typed in the dialog, and which row is chosen.
    text: std.ArrayList(u8) = .empty,
    row: usize = 0,
    /// The size of one character, in units and for this scale.
    cell: [2]f32 = .{ 8, 18 },
    scale: f32 = 1,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, command: []const []const u8, file: ?[]const u8, wake: *const fn () callconv(.c) void) !App {
        const arena = try gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(gpa);
        var app: App = .{ .gpa = gpa, .io = io, .command = command, .viewers = .{ .io = io, .wake = wake }, .wake = wake, .file = file, .arena = arena, .config = .{ .arena = arena.allocator() } };
        try app.reload();
        return app;
    }

    pub fn deinit(app: *App) void {
        while (app.panes.items.len > 0) app.close(app.panes.items[0]);
        app.viewers.deinit();
        if (app.proxy) |p| p.destroy();
        app.panes.deinit(app.gpa);
        app.tabs.deinit(app.gpa);
        app.left.deinit(app.gpa);
        app.text.deinit(app.gpa);
        app.shut();
        if (app.problem) |p| app.gpa.free(p);
        app.arena.deinit();
        app.gpa.destroy(app.arena);
    }

    pub fn theme(app: *const App) *const config_mod.Theme {
        return app.config.theme(app.dark);
    }

    /// Read the settings.
    fn reload(app: *App) !void {
        const arena = try app.gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(app.gpa);
        const a = arena.allocator();
        const new: Config = if (app.file) |file| .load(a, app.io, file) else .{ .arena = a };
        var bound: std.ArrayList(vp.ui.keys.Binding) = .empty;
        for (std.enums.values(Action)) |action| for (try new.keysFor(a, action)) |keys| try bound.append(a, .{ .keys = keys, .command = actions.info.get(action).name });
        app.arena.deinit();
        app.gpa.destroy(app.arena);
        app.arena = arena;
        app.config = new;
        app.keymap = .{bound.items};
        app.viewers.forget();
        app.dark = new.is_dark;
        app.text_size = new.font_size;
        const clock = vp.local_time.choose(new.time_zone, new.twelve_hours);
        for (app.panes.items) |pane| {
            try pane.screen.set(app.options());
            pane.screen.clipboard = std.meta.stringToEnum(@FieldType(Screen, "clipboard"), @tagName(new.clipboard_write)).?;
            pane.theme(app.theme());
        }
        clock catch {
            vp.local_time.choose(null, new.twelve_hours) catch {};
            app.fail("There is no time zone \"{s}\". They look like Europe/Berlin.", .{new.time_zone.?});
        };
        if (new.problems.items.len > 0) app.fail("{s}", .{try std.mem.join(a, " ", new.problems.items)});
    }

    fn options(app: *const App) screens.Options {
        const c = &app.config;
        return .{ .scrollback = c.scrollback, .images = c.image_storage, .contrast = c.minimum_contrast, .cursor = c.cursor_style, .blink = c.cursor_blink };
    }

    fn fail(app: *App, comptime format: []const u8, args: anytype) void {
        if (app.problem) |p| app.gpa.free(p);
        app.problem = std.fmt.allocPrint(app.gpa, format, args) catch null;
    }

    /// The one that gets the keyboard.
    pub fn active(app: *const App) *Pane {
        return app.tabs.items[app.current].active;
    }

    pub const Where = enum { tab, beside, below };

    /// Run the command once more: in a new tab, or beside or below this one.
    pub fn open(app: *App, where: Where) !void {
        return app.openWith(where, null);
    }

    /// The same for another program.
    fn openWith(app: *App, where: Where, program: ?[]const []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(app.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const pane = try app.gpa.create(Pane);
        errdefer app.gpa.destroy(pane);
        const near = if (app.tabs.items.len > 0) app.active() else null;
        const size: Pty.Size = if (near != null and near.?.size.cols > 0) near.?.size else .{ .cols = 80, .rows = 24 };
        const screen = try Screen.create(app.gpa, size.cols, size.rows, app.theme(), app.options());
        errdefer screen.destroy();
        var secret: [8]u8 = undefined;
        app.io.random(&secret);
        screen.results.secret = std.fmt.bytesToHex(secret, .lower);
        screen.results.viewers = &app.viewers;
        screen.line = app.cell[1];
        // Until the first layout, about right.
        try screen.resize(size.cols, size.rows, .{ @intFromFloat(@max(1, @round(app.cell[0] * app.scale))), @intFromFloat(@max(1, app.cell[1] * app.scale)) });
        const split: ?*Split = if (where == .tab) null else try app.gpa.create(Split);
        errdefer if (split) |s| app.gpa.destroy(s);
        try app.tabs.ensureUnusedCapacity(app.gpa, 1);
        try app.panes.ensureUnusedCapacity(app.gpa, 1);
        const argv = program orelse app.command;
        const start: shell.Start = if (app.marks) |dir| (if (app.config.shell_integration) try shell.start(a, dir, argv) else .{ .argv = argv }) else .{ .argv = argv };
        const door: ?guests.Door = guests.Door.open(app.next_id, app.wake) catch null;
        errdefer if (door) |d| d.close();
        var env: std.ArrayList([]const u8) = .fromOwnedSlice(try a.dupe([]const u8, start.env));
        if (door) |d| try env.append(a, try d.address(a));
        const folder = (if (near != null and app.config.inherit_folder) near.?.pty.folder(a) else null) orelse if (near == null) app.config.working_directory else null;
        screen.clipboard = std.meta.stringToEnum(@FieldType(Screen, "clipboard"), @tagName(app.config.clipboard_write)).?;
        // The next layout tells it the real size.
        pane.* = .{ .id = app.next_id, .gpa = app.gpa, .screen = screen, .slots = &app.next_slot, .door = door, .size = .{ .cols = 0, .rows = 0 }, .pty = try .start(start.argv, .{ .folder = folder, .env = env.items }, size, app.wake) };
        app.panes.appendAssumeCapacity(pane);
        if (split) |s| {
            const tab = &app.tabs.items[app.current];
            tab.zoomed = false;
            const place = tab.root.find(tab.active).?;
            s.* = .{ .id = app.next_id + 1, .parts = .{ place.*, .{ .pane = pane } }, .stacked = where == .below };
            place.* = .{ .split = s };
            tab.active = pane;
        } else {
            app.current = @min(app.current + 1, app.tabs.items.len);
            app.tabs.insertAssumeCapacity(app.current, .{ .id = app.next_id + 1, .root = .{ .pane = pane }, .active = pane });
        }
        app.next_id += 2;
        app.focus = .pane;
    }

    fn close(app: *App, pane: *Pane) void {
        for (app.tabs.items, 0..) |*tab, i| {
            if (tab.root == .pane and tab.root.pane == pane) {
                if (tab.name) |n| app.gpa.free(n);
                _ = app.tabs.orderedRemove(i);
                if (app.current > i or app.current >= app.tabs.items.len) app.current -|= 1;
                break;
            }
            if (tab.root.remove(app.gpa, pane)) |near| {
                if (tab.active == pane) tab.active = near;
                tab.zoomed = false;
                break;
            }
        }
        for (app.panes.items, 0..) |each, i| if (each == pane) {
            _ = app.panes.orderedRemove(i);
            break;
        };
        if (app.dialog == null) app.focus = .pane;
        while (pane.guests.items.len > 0) app.leave(pane, 0);
        pane.guests.deinit(app.gpa);
        if (pane.door) |d| d.close();
        pane.offer.deinit();
        for (pane.pictures.items) |p| app.left.append(app.gpa, p.slot) catch {};
        pane.pictures.deinit(app.gpa);
        pane.unhint();
        pane.pty.stop();
        pane.screen.destroy();
        for ([_]?[]const u8{ pane.paste, pane.opening, pane.clip }) |text| if (text) |v| app.gpa.free(v);
        pane.query.deinit(app.gpa);
        pane.covered.deinit(app.gpa);
        app.gpa.destroy(pane);
    }

    fn leave(app: *App, pane: *Pane, at: usize) void {
        const g = pane.guests.orderedRemove(at);
        if (app.proxy) |p| p.forget(&g.source) catch {};
        g.destroy();
        if (pane.guests.items.len == 0) pane.lines = false;
        if (app.dialog == null) app.focus = .pane;
    }

    /// Apps that came, what they sent, and those that went.
    fn visits(app: *App, pane: *Pane) !void {
        const door = pane.door orelse return;
        var stack: std.heap.StackFallbackAllocator(256) = std.heap.stackFallback(256, app.gpa);
        const a = stack.get();
        const came = try door.take(a);
        defer a.free(came);
        for (came) |link| {
            try pane.guests.ensureUnusedCapacity(app.gpa, 1);
            const g = Guest.create(app.next_id, link) catch |err| {
                link.close();
                return err;
            };
            app.next_id += 1;
            pane.guests.appendAssumeCapacity(g);
            pane.lines = false;
            if (app.dialog == null) app.focus = .pane;
        }
        var i: usize = 0;
        while (i < pane.guests.items.len) {
            if (pane.guests.items[i].read()) i += 1 else app.leave(pane, i);
        }
    }

    /// Before the host gets an event.
    pub fn listen(app: *App, host: *vp.ui.Host) !void {
        if (app.proxy == null) {
            for (app.panes.items) |p| if (p.guests.items.len > 0 or p.screen.results.files()) break {
                app.proxy = try .attach(app.gpa, host);
                app.viewers.proxy = app.proxy;
            } else {};
        }
        if (app.proxy) |p| p.listen();
    }

    /// After the frame is finished.
    pub fn settle(app: *App) !void {
        const p = app.proxy orelse return;
        try p.settle();
        for (app.panes.items) |pane| for (pane.guests.items) |g| g.write();
        app.viewers.write();
    }

    fn closeTab(app: *App, at: usize) void {
        const id = app.tabs.items[at].id;
        while (app.tabs.items.len > at and app.tabs.items[at].id == id) app.close(app.tabs.items[at].root.first());
    }

    /// Take what the programs printed. Returns whether any is left.
    pub fn read(app: *App) bool {
        app.viewers.read();
        var i: usize = 0;
        while (i < app.panes.items.len) {
            const pane = app.panes.items[i];
            const data = pane.pty.take();
            defer pane.pty.free(data);
            pane.screen.feed(data);
            _ = pane.screen.settle();
            app.offered(pane) catch |err| std.log.warn("an app was not offered: {t}", .{err});
            pane.send();
            app.visits(pane) catch |err| std.log.warn("an app could not connect: {t}", .{err});
            if (pane.pty.over()) app.close(pane) else i += 1;
        }
        return app.panes.items.len > 0;
    }

    /// Apps that programs offer with marks, and what is said between the two.
    fn offered(app: *App, pane: *Pane) !void {
        const heard = &pane.screen.heard;
        const offer = &pane.offer;
        if (heard.list.items.len == 0 and offer.state == .none) return;
        const door = pane.door orelse return;
        var arena: std.heap.ArenaAllocator = .init(app.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        offer.hear(heard.list.items, .{
            .address = try door.address(a),
            .vp = if (std.c.getenv("VP")) |path| std.mem.span(path) else try std.process.executablePathAlloc(app.io, a),
            .group = pane.pty.front() orelse 0,
            .out = &pane.screen.out,
            .backlog = pane.pty.backlog(),
            .wake = app.wake,
            .io = app.io,
        });
        for (heard.list.items) |s| s.deinit();
        heard.list.clearRetainingCapacity();
        heard.all = offer.state == .running;
        if (offer.problem) |why| {
            pane.screen.write(try std.fmt.allocPrint(a, "\r\nvp: {s}\r\n", .{try @import("package.zig").clean(a, why, 400)}));
            app.gpa.free(why);
            offer.problem = null;
        }
    }

    // ── The page ──────────────────────────────────────────────────────

    pub fn build(app: *App, ui: *Ui) !void {
        _ = ui.begin("terminal", .box, .{ .direction = .column, .flex = 1, .background = .token(Token.surface) });
        defer ui.end();
        app.asked = false;
        if (app.proxy) |p| p.again();
        if (app.tabs.items.len > 0) if (ui.asked()) |name| if (actions.named(name)) |action| {
            ui.input.asked = null;
            ui.refresh();
            try app.run(ui, action);
        };
        try app.heed(ui);
        if (app.tabs.items.len == 0) {
            ui.close();
            return;
        }
        if (app.tabs.items.len > 1) try app.strip(ui);
        if (app.problem) |p| {
            const row = ui.begin("problem", .box, .{ .direction = .row, .@"align" = .center, .gap = 8, .padding = .{ .uniform = 6 } });
            defer ui.end();
            row.props.role = .status;
            ui.look(w.text(ui, try ui.arena.dupe(u8, p))).flex = 1;
            if (w.button(ui, "dismiss", .{ .label = "Dismiss" })) {
                app.gpa.free(p);
                app.problem = null;
                app.focus = .pane;
            }
        }
        if (app.tabs.items.len == 0) return ui.close();
        const tab = &app.tabs.items[app.current];
        if (tab.zoomed) try app.canvas(ui, tab, tab.active, 1) else try app.part(ui, tab, tab.root, 1);
        ui.windowTitle(try app.titleOf(ui.arena, tab, app.current));
        try app.dialogs(ui, tab.active);
        if (app.tabs.items.len > 0) app.active().send();
    }

    /// Everything that the user has to answer.
    fn dialogs(app: *App, ui: *Ui, pane: *Pane) !void {
        if (pane.paste) |text| switch (forms.confirm(ui, "paste", .{ .title = "Paste several lines?", .message = "The program may run each line at once.", .ok = "Paste" })) {
            .none => return,
            .ok => {
                _ = try pane.screen.paste(text, true);
                app.drop(&pane.paste);
            },
            else => app.drop(&pane.paste),
        };
        if (pane.clip) |text| {
            var end = @min(text.len, 200);
            while (end < text.len and text[end] & 0xC0 == 0x80) end -= 1;
            const message = try std.fmt.allocPrint(ui.arena, "It is: {s}{s}", .{ text[0..end], if (end < text.len) "…" else "" });
            switch (forms.confirm(ui, "clip", .{ .title = "Let the program fill the clipboard?", .message = message, .ok = "Allow", .other = "Always here" })) {
                .none => return,
                .ok, .other => |answer| {
                    ui.copy(text);
                    if (answer == .other) pane.screen.clipboard = .allow;
                },
                .cancel => {},
            }
            app.drop(&pane.clip);
        }
        const wanted = app.dialog orelse {
            for (app.panes.items) |each| if (app.config.confirm_close and each.pty.guest() != null) {
                ui.unsaved();
                break;
            };
            if (ui.closeAsked()) app.dialog = .{ .close = .window };
            return;
        };
        switch (wanted) {
            .commands => try app.commands(ui),
            .rename => {
                const box = w.dialog(ui, "rename", "Rename tab", 360);
                defer ui.end();
                const field = w.fieldNode(ui, "name", .{ .name = "Name", .value = app.text.items, .placeholder = "As the program says" });
                if (app.focus != .none) {
                    ui.focus(field);
                    app.asked = true;
                }
                if (ui.edited(field)) |text| try app.write(&app.text, text);
                if (ui.dismissed(box)) app.shut() else if (ui.submitted(field)) {
                    const tab = &app.tabs.items[app.current];
                    if (tab.name) |old| app.gpa.free(old);
                    tab.name = null;
                    if (app.text.items.len > 0) tab.name = try app.gpa.dupe(u8, app.text.items);
                    app.shut();
                }
            },
            .close => |what| {
                const name = for (app.panes.items) |each| {
                    if (what == .terminal and each != pane) continue;
                    if (what == .tab and app.tabs.items[app.current].root.find(each) == null) continue;
                    if (each.pty.guest() != null) break each.pty.name(ui.arena) orelse "A program";
                } else "A program";
                switch (forms.confirm(ui, "close", .{ .title = "Close it anyway?", .message = try std.fmt.allocPrint(ui.arena, "{s} is still running and would end.", .{name}), .ok = "Close" })) {
                    .none => {},
                    .ok => {
                        app.shut();
                        switch (what) {
                            .terminal => app.close(pane),
                            .tab => app.closeTab(app.current),
                            .window => while (app.panes.items.len > 0) app.close(app.panes.items[0]),
                        }
                        if (app.tabs.items.len == 0) ui.close();
                    },
                    else => app.shut(),
                }
            },
            .link => |address| switch (forms.confirm(ui, "link", .{ .title = "Open this?", .message = try std.fmt.allocPrint(ui.arena, "{s}\nAddresses of this kind can start other programs.", .{address}), .ok = "Open", .other = "Copy" })) {
                .none => {},
                else => |answer| {
                    if (answer == .ok) ui.openLink(address);
                    if (answer == .other) ui.copy(address);
                    app.shut();
                },
            },
        }
    }

    fn drop(app: *App, text: *?[]const u8) void {
        app.gpa.free(text.*.?);
        text.* = null;
        app.focus = .pane;
    }

    /// No dialog any more.
    fn shut(app: *App) void {
        if (app.dialog) |d| if (d == .link) app.gpa.free(d.link);
        app.dialog = null;
        app.focus = .pane;
    }

    fn write(app: *App, to: *std.ArrayList(u8), text: []const u8) !void {
        const own = try app.gpa.dupe(u8, text);
        defer app.gpa.free(own);
        to.clearRetainingCapacity();
        try to.appendSlice(app.gpa, own);
    }

    /// All that can be done, to choose from by typing a part of its name.
    fn commands(app: *App, ui: *Ui) !void {
        const box = w.dialog(ui, "commands", "Commands", 460);
        defer ui.end();
        const field = w.fieldNode(ui, "wanted", .{ .name = "Search commands", .value = app.text.items, .placeholder = "Type to search" });
        if (app.focus != .none) {
            ui.focus(field);
            app.asked = true;
        }
        if (ui.edited(field)) |text| {
            try app.write(&app.text, text);
            app.row = 0;
        }
        var found: std.ArrayList(Action) = .empty;
        for (std.enums.values(Action)) |action| {
            const i = actions.info.get(action);
            if (i.hidden or action == .command_palette) continue;
            var words = std.mem.tokenizeScalar(u8, app.text.items, ' ');
            while (words.next()) |word| {
                if (std.ascii.indexOfIgnoreCase(i.title, word) == null) break;
            } else try found.append(ui.arena, action);
        }
        if (ui.pressed(box, "ArrowDown")) app.row += 1;
        if (ui.pressed(box, "ArrowUp")) app.row -|= 1;
        if (ui.pressed(box, "PageDown")) app.row += 10;
        if (ui.pressed(box, "PageUp")) app.row -|= 10;
        app.row = @min(app.row, found.items.len -| 1);
        var chosen: ?Action = if (ui.submitted(field) and found.items.len > 0) found.items[app.row] else null;
        const row_height = 28;
        const shown: usize = 10;
        const list = ui.begin("found", .box, .{ .role = .listbox, .direction = .column, .height = .{ .number = shown * row_height } });
        list.props.name = "Commands";
        const top = ui.state("top", struct { at: f64 }, .{ .at = 0 });
        const last: f64 = @floatFromInt(found.items.len -| shown);
        _ = ui.scrolled(list, &top.at, last * row_height);
        const seen = ui.state("seen", struct { row: usize }, .{ .row = 0 });
        if (seen.row != app.row) top.at = std.math.clamp(top.at, @as(f64, @floatFromInt((app.row + 1) -| shown)) * row_height, @as(f64, @floatFromInt(app.row)) * row_height);
        seen.row = app.row;
        const first: usize = @intFromFloat(@min(last, @max(0, top.at / row_height)));
        for (found.items[first..@min(found.items.len, first + shown)], first..) |action, i| {
            const info = actions.info.get(action);
            const item = ui.begin(@tagName(action), .box, .{ .role = .option, .interactive = .clickable, .tab_index = -1 });
            defer ui.end();
            item.props.name = info.title;
            item.props.states = if (i == app.row) &.{"selected"} else &.{};
            ui.dress(item, .menu_item);
            ui.look(item).height = .{ .number = row_height };
            _ = w.text(ui, info.title);
            _ = ui.add(null, .box, .{ .flex = 1 });
            if (ui.keysFor(info.name, null)) |keys| ui.dress(w.text(ui, w.keysLabel(ui, keys)), .menu_keys);
            if (ui.clicked(item)) chosen = action;
        }
        ui.end();
        if (found.items.len == 0) _ = w.text(ui, "Nothing has this name.");
        if (ui.dismissed(box)) return app.shut();
        if (chosen) |action| {
            app.shut();
            try app.run(ui, action);
        }
    }

    /// What the programs asked for since the last time.
    fn heed(app: *App, ui: *Ui) !void {
        for (app.tabs.items, 0..) |*tab, i| for (app.panes.items) |pane| {
            if (tab.root.find(pane) == null) continue;
            const s = pane.screen;
            if (s.settle()) |ms| ui.wake(ms);
            const asks = &s.asks;
            // Then it is clear whether its program is still there.
            if (pane.offer.doubt != null) ui.wake(1000);
            const watched = ui.active() and i == app.current and (tab.active == pane or !tab.zoomed);
            if (watched) tab.marked = false;
            var mark = asks.rang;
            if (asks.notice) |n| if (!watched and app.config.notifications) {
                ui.notify(if (n.title.len > 0) n.title else try app.titleOf(ui.arena, tab, i), n.body);
                mark = true;
            };
            if (asks.ended) |e| if (e.after >= app.config.notify_after and (app.config.notify_finish == .always or (app.config.notify_finish == .unfocused and !watched))) {
                ui.notify(if (e.code != null and e.code.? != 0) "A command failed" else "A command is done", try app.titleOf(ui.arena, tab, i));
                mark = true;
            };
            if (mark and !watched) tab.marked = true;
            if (mark and !ui.active()) ui.attention();
            if (asks.clip) |c| {
                if (c.selection) {
                    if (s.clipboard == .allow) ui.copySelected(c.text);
                } else if (s.clipboard == .allow) ui.copy(c.text) else {
                    if (pane.clip) |old| app.gpa.free(old);
                    pane.clip = null;
                    pane.clip = try app.gpa.dupe(u8, c.text);
                }
            }
            s.forget();
        };
    }

    fn titleOf(app: *App, a: std.mem.Allocator, tab: *const Tab, i: usize) ![]const u8 {
        _ = app;
        if (tab.name) |n| return a.dupe(u8, n);
        if (tab.active.title()) |v| return a.dupe(u8, v);
        return tab.active.pty.name(a) orelse std.fmt.allocPrint(a, "Terminal {d}", .{i + 1});
    }

    fn part(app: *App, ui: *Ui, tab: *Tab, p: Part, flex: f32) !void {
        const s = switch (p) {
            .pane => |pane| return app.canvas(ui, tab, pane, flex),
            .split => |s| s,
        };
        const box = ui.begin(s.id, .box, .{});
        defer ui.end();
        ui.look(box).flex = flex;
        ui.look(box).direction = if (s.stacked) .column else .row;
        try app.part(ui, tab, s.parts[0], s.percent);
        if (w.splitter(ui, "divider", .{ .name = "Between terminals", .stacked = s.stacked, .percent = s.percent, .min = 10, .max = 90 })) |v| s.percent = v;
        try app.part(ui, tab, s.parts[1], 100 - s.percent);
    }

    /// The app of a program. It gets the keys, except those of the terminal.
    fn visitor(app: *App, ui: *Ui, tab: *Tab, pane: *Pane, g: *Guest, flex: f32) !void {
        const p = app.proxy orelse return;
        const box = p.mount(ui, g.id, &g.source, .{});
        ui.look(box).flex = flex;
        box.props.name = if (pane.title()) |v| try ui.arena.dupe(u8, v) else "App";
        pane.node = box.id;
        if (app.focus == .pane) {
            if (pane != tab.active) return;
            if (!ui.holdsFocus(box)) ui.blur();
            p.active = &g.source;
            app.asked = true;
        } else if (p.active == &g.source) tab.active = pane;
    }

    fn canvas(app: *App, ui: *Ui, tab: *Tab, pane: *Pane, flex: f32) !void {
        if (pane.guest()) |g| return app.visitor(ui, tab, pane, g, flex);
        const screen = pane.screen;
        const area = ui.begin(pane.id, .canvas, .{ .role = .img, .interactive = .focusable, .flags = .{ .keys = true } });
        ui.look(area).flex = flex;
        ui.look(area).background = .{ .literal = try draw_mod.hex(ui.arena, if (screen.rows.items.len > 0) screens.color(screen.colors.background) else app.theme().bg) };
        area.props.name = if (pane.title()) |v| try ui.arena.dupe(u8, v) else "Terminal";
        area.props.description = try screen.words(ui.arena);
        pane.node = area.id;
        if (app.focus == .pane) {
            if (pane == tab.active) {
                ui.focus(area);
                app.asked = true;
            }
        } else if (ui.focused(area)) {
            tab.active = pane;
            if (app.proxy) |p| p.active = null;
        }
        pane.used = pane == tab.active;
        if (app.config.focus_follows_mouse and !pane.used and app.focus == .none and app.dialog == null and ui.hovered(area) and pane.typing == null) {
            tab.active = pane;
            app.focus = .pane;
            ui.refresh();
        }
        const attended = ui.active() and ui.focused(area);
        if (attended != pane.told) {
            pane.told = attended;
            try screen.attend(attended);
        }
        const cursor = try app.input(ui, pane, area);
        ui.look(area).cursor = cursor;
        // Blinks after a key, but not forever: that would keep the computer busy.
        pane.lit = true;
        if (ui.time()) |now| {
            const since = now - (pane.touched orelse now);
            if (pane.touched == null) pane.touched = now;
            if (attended and !ui.host.view.still and screen.rows.items.len > 0 and screen.cursor.blinking and since < BLINKING) {
                pane.lit = @mod(since, 2 * BLINK) < BLINK;
                ui.wake(BLINK - @mod(since, BLINK));
            }
            if (screen.animate(now)) |after| ui.wake(after);
            if (screen.holding != null and pane.waits(0.15)) ui.wake(150);
        }
        try app.menu(ui, pane, area);
        pane.covered.clearRetainingCapacity();
        // While searching they are text, to show what was found.
        if (screen.results.all.items.len > 0 and pane.query.items.len == 0) try app.results(ui, pane, area);
        try app.wheel(ui, pane, area);
        ui.end();
        try app.scrollBar(ui, pane, area);
        if (pane.searching) try app.search(ui, pane, area);
        pane.send();
    }

    fn wheel(app: *App, ui: *Ui, pane: *Pane, area: *const Node) !void {
        const by = ui.wheel(area) orelse return;
        pane.unhint();
        if (ui.host.viewer.core.modifiers & Mod.control != 0) {
            app.text_size = std.math.clamp(app.text_size - std.math.sign(by[1]), 5, 100);
            return;
        }
        pane.turned = ui.time();
        const box = if (ui.host.frame) |*f| f.bounds(area.id) orelse return else return;
        const at = ui.host.pointer;
        try pane.screen.wheel(by[1] / WHEEL_ROW * app.config.scroll_speed, .{
            @max(0, (at[0] - box.x - app.config.padding[0]) * app.scale),
            @max(0, (at[1] - box.y - app.config.padding[1]) * app.scale),
        });
    }

    /// The data that programs showed, over the lines that belong to them.
    fn results(app: *App, ui: *Ui, pane: *Pane, area: *Node) !void {
        const screen = pane.screen;
        // Where they are now, and not when the last frame was drawn.
        if (pane.hints == null and !pane.waits(0.15)) try screen.update();
        const line = app.cell[1];
        var used = false;
        for (try screen.results.seen(screen, ui.arena)) |s| {
            try pane.covered.append(app.gpa, .{ s.first, s.end });
            const rows: f32 = @floatFromInt(s.end - s.first);
            const y = app.config.padding[1] + @as(f32, @floatFromInt(s.first)) * line;
            // Cut off where its lines are out of sight, or no longer its own.
            const frame = ui.begin(s.result.id, .scroll, .{ .role = .group, .place = .{ .side = .over } });
            ui.extra(frame).place.?.x = app.config.padding[0];
            ui.extra(frame).place.?.y = y;
            var width = @max(100, pane.bounds.width - 2 * app.config.padding[0] - 6);
            // A picture is only as wide as it will be.
            if (s.result.shows == .file) if (s.result.shows.file.size) |size| {
                const high = @as(f32, @floatFromInt(s.rows)) * line - 4;
                width = std.math.clamp(@as(f32, @floatFromInt(size[0])) * @min(1, high / @as(f32, @floatFromInt(@max(1, size[1])))), 60, width);
            };
            ui.look(frame).width = .{ .number = width };
            ui.look(frame).height = .{ .number = rows * line };
            frame.props.scroll_top = @as(f32, @floatFromInt(@as(i32, s.first) - s.top)) * line;
            ui.extra(frame).extent = .{ .width = 1, .height = 1 };
            frame.props.name = if (s.result.name.len > 0) s.result.name else "Result";
            const inside = ui.begin("inside", .box, .{ .direction = .column, .padding = .{ .sides = .{ 2, 0, 2, 0 } } });
            ui.look(inside).height = .{ .number = @as(f32, @floatFromInt(s.rows)) * line };
            ui.look(inside).width = .{ .number = width };
            ui.look(inside).background = ui.look(area).background;
            switch (s.result.shows) {
                .table => |*x| vp.present.show(ui, "view", &x.data.all, &x.view, s.result.options(line)),
                .file => |v| if (app.proxy) |p| {
                    if (v.show()) |source| p.mount(ui, "file", source, .{}).props.name = frame.props.name else {
                        const why = @import("package.zig").clean(ui.arena, v.hosted.ended orelse "", 200) catch "";
                        _ = w.text(ui, try std.fmt.allocPrint(ui.arena, "{s} stopped, because {s}.", .{ v.module.about.name, why }));
                    }
                } else ui.refresh(),
            }
            ui.end();
            ui.end();
            if (!ui.holdsFocus(frame)) continue;
            used = true;
            app.tabs.items[app.current].active = pane;
            // What is typed is for the program, unless a field takes it.
            if (ui.typed(frame)) |text| {
                try screen.say(text);
                app.focus = .pane;
            } else if (ui.pressed(frame, "Escape")) app.focus = .pane;
        }
        // The one that had the keys is out of sight.
        if (pane.inside and !used and ui.host.viewer.core.focus_node == null) app.focus = .pane;
        pane.inside = used;
    }

    fn menu(app: *App, ui: *Ui, pane: *Pane, area: *const Node) !void {
        const list = [_]Action{ .copy, .paste, .select_all, .search, .open_links, .copy_output, .split_right, .split_down, .toggle_split_zoom, .rename_tab, .new_tab, .close_surface };
        var items: [list.len]w.Item = undefined;
        for (&items, list) |*item, action| {
            const info = actions.info.get(action);
            item.* = .{ .label = info.title, .action = info.name, .apart = action == .search or action == .split_right or action == .rename_tab };
            if (action == .copy) item.disabled = !pane.screen.selecting();
        }
        if (w.contextMenu(ui, area, "Terminal", &items)) |i| {
            app.focus = .pane;
            app.tabs.items[app.current].active = pane;
            try app.run(ui, list[i]);
        }
    }

    fn scrollBar(app: *App, ui: *Ui, pane: *Pane, area: *const Node) !void {
        const place = pane.screen.place();
        pane.bar = null;
        if (app.config.scrollbar == .never or place.total <= place.len) return;
        ui.group(pane.id);
        defer ui.endGroup();
        const track = ui.add("bar", .box, .{ .interactive = .clickable, .tab_index = -1, .width = .{ .number = 10 }, .place = .{ .side = .over, .@"align" = .end, .align_y = .fill } });
        ui.extra(track).place.?.anchor = area.id;
        // A wheel, keys and commands do the same, so it is only for the pointer.
        track.props.name = "Scroll";
        const height = pane.bounds.height;
        if (ui.dragged(track)) |by| {
            const r = pane.thumb(height);
            const box = if (ui.host.frame) |*f| f.bounds(track.id) orelse return else return;
            if (pane.grabbed == null) {
                const y = ui.host.pointer[1] - box.y;
                // Beside the handle, it comes to the pointer.
                pane.grabbed = if (y >= r[0] and y < r[0] + r[1]) r[0] else y - r[1] / 2;
            }
            const free: f32 = @floatFromInt(place.total - place.len);
            const to = std.math.clamp((pane.grabbed.? + by[1]) / @max(1, height - r[1]), 0, 1);
            pane.screen.scrollTo(@intFromFloat(@round(to * free)));
        }
        if (pane.grabbed != null and !ui.held(track)) {
            pane.grabbed = null;
            app.focus = .pane;
        }
        const away = place.offset + place.len < place.total;
        pane.bar = if (ui.hovered(track) or pane.grabbed != null) .wide else if (away) .thin else null;
    }

    fn search(app: *App, ui: *Ui, pane: *Pane, area: *const Node) !void {
        const screen = pane.screen;
        ui.group(pane.id);
        defer ui.endGroup();
        const box = ui.begin("search", .box, .{ .role = .group, .direction = .row, .@"align" = .center, .gap = 6, .place = .{ .side = .over, .@"align" = .end, .gap = 8 } });
        defer ui.end();
        ui.dress(box, .panel);
        ui.extra(box).place.?.anchor = area.id;
        ui.look(box).padding = .{ .uniform = 6 };
        ui.look(box).direction = .row;
        ui.look(box).@"align" = .center;
        ui.look(box).width = .{ .number = @min(380, @max(200, pane.bounds.width - 32)) };
        const field = w.fieldNode(ui, "text", .{ .name = "Search", .value = pane.query.items, .placeholder = "Search" });
        ui.look(field).flex = 1;
        ui.look(field).min_width = 60;
        if (app.focus == .field and app.dialog == null and app.tabs.items[app.current].active == pane) {
            ui.focus(field);
            app.asked = true;
        }
        if (ui.edited(field)) |text| {
            try app.write(&pane.query, text);
            try screen.find(pane.query.items);
            pane.jump = true;
        }
        const back = ui.modifiers() & Mod.shift != 0;
        const next = ui.submitted(field);
        var up = next and !back or ui.pressed(box, "ArrowUp");
        const down = next and back or ui.pressed(box, "ArrowDown");
        const done = screen.searchOn(8);
        if (!done) ui.wake(0);
        var found = screen.found();
        if (pane.jump and found.count > 0 and (done or found.count > 50)) {
            pane.jump = false;
            up = true;
        }
        if (up or down) {
            screen.seek(up);
            found = screen.found();
        }
        const count = if (pane.query.items.len == 0) "" else if (found.count == 0) (if (done) "None" else "…") else if (found.at) |at| try std.fmt.allocPrint(ui.arena, "{d} of {d}", .{ at + 1, found.count }) else try std.fmt.allocPrint(ui.arena, "{d}", .{found.count});
        const said = w.text(ui, count);
        said.props.role = .status;
        ui.look(said).min_width = 64;
        if (w.button(ui, "older", .{ .label = "Previous match", .icon = .arrow_left, .icon_only = true })) screen.seek(true);
        if (w.button(ui, "newer", .{ .label = "Next match", .icon = .arrow_right, .icon_only = true })) screen.seek(false);
        if (w.button(ui, "done", .{ .label = "Close search", .icon = .close, .icon_only = true }) or ui.pressed(box, "Escape")) {
            pane.searching = false;
            pane.query.clearRetainingCapacity();
            try screen.find("");
            app.focus = .pane;
            ui.refresh();
        }
    }

    // ── What the user can do ──────────────────────────────────────────

    fn run(app: *App, ui: *Ui, action: Action) !void {
        const n = app.tabs.items.len;
        if (n == 0) return;
        const tab = &app.tabs.items[app.current];
        const pane = tab.active;
        const screen = pane.screen;
        switch (action) {
            .new_tab => app.openShown(.tab, null),
            .split_right => app.openShown(.beside, null),
            .split_down => app.openShown(.below, null),
            .split => app.openShown(if (pane.bounds.width >= pane.bounds.height) .beside else .below, null),
            .new_window => app.window(ui) catch |err| app.fail("No new window: {t}", .{err}),
            .close_surface => app.closeAsk(ui, .terminal),
            .close_tab => app.closeAsk(ui, .tab),
            .next_tab => app.go((app.current + 1) % n),
            .previous_tab => app.go((app.current + n - 1) % n),
            .move_tab_left => app.move(app.current, (app.current + n - 1) % n),
            .move_tab_right => app.move(app.current, (app.current + 1) % n),
            .tab_1, .tab_2, .tab_3, .tab_4, .tab_5, .tab_6, .tab_7, .tab_8 => {
                const i = @intFromEnum(action) - @intFromEnum(Action.tab_1);
                if (i < n) app.go(i);
            },
            .last_tab => app.go(n - 1),
            .next_split, .previous_split => {
                var at: usize = 0;
                var mine: std.ArrayList(*Pane) = .empty;
                try leaves(tab.root, ui.arena, &mine);
                for (mine.items, 0..) |each, i| if (each == pane) {
                    at = i;
                };
                const count = mine.items.len;
                tab.active = mine.items[if (action == .next_split) (at + 1) % count else (at + count - 1) % count];
                if (count > 1) tab.zoomed = false;
                app.focus = .pane;
            },
            .split_to_left => app.toward(-1, 0),
            .split_to_right => app.toward(1, 0),
            .split_to_up => app.toward(0, -1),
            .split_to_down => app.toward(0, 1),
            .grow_left => _ = nudge(tab.root, pane, false, -4),
            .grow_right => _ = nudge(tab.root, pane, false, 4),
            .grow_up => _ = nudge(tab.root, pane, true, -4),
            .grow_down => _ = nudge(tab.root, pane, true, 4),
            .equalize_splits => _ = even(tab.root, null),
            .toggle_split_zoom => {
                tab.zoomed = !tab.zoomed and tab.root == .split;
                app.focus = .pane;
            },
            .copy => if (try screen.selected(ui.arena)) |text| ui.copy(text),
            .paste => ui.paste(),
            .paste_selection => ui.pasteSelected(),
            .select_all => screen.selectAll(),
            .search => {
                pane.searching = true;
                app.focus = .field;
            },
            .search_next => screen.seek(true),
            .search_previous => screen.seek(false),
            .open_links, .copy_links => try app.hint(pane, action == .copy_links),
            .line_up => screen.lines(-1),
            .line_down => screen.lines(1),
            .page_up => screen.page(false),
            .page_down => screen.page(true),
            .top => screen.edge(false),
            .bottom => screen.edge(true),
            .previous_prompt => screen.prompts(-1),
            .next_prompt => screen.prompts(1),
            .show_scrollback => if (try screen.everything(ui.arena)) |text| app.pager(ui, text, true),
            .show_output => if (try screen.output(ui.arena, true)) |text| app.pager(ui, text, false) else app.fail("There is no last output. The shell has to tell where commands begin.", .{}),
            .copy_output => if (try screen.output(ui.arena, false)) |text| ui.copy(text) else app.fail("There is no last output. The shell has to tell where commands begin.", .{}),
            .clear_screen => if (!screen.alone()) {
                screen.feed("\x1b[H\x1b[2J\x1b[3J");
                // The shell shows its prompt again.
                try screen.say("\x0c");
            },
            .reset => {
                screen.feed("\x1bc");
                screen.progress = null;
                try screen.say("\x0c");
            },
            .larger => app.text_size = @min(100, app.text_size + 1),
            .smaller => app.text_size = @max(5, app.text_size - 1),
            .standard_size => app.text_size = app.config.font_size,
            .toggle_fullscreen => ui.fullscreen(),
            .toggle_theme => {
                app.dark = !app.dark;
                for (app.panes.items) |each| each.theme(app.theme());
            },
            .toggle_app => {
                pane.lines = !pane.lines and pane.guests.items.len > 0;
                app.focus = .pane;
            },
            .rename_tab => {
                try app.write(&app.text, tab.name orelse "");
                app.dialog = .rename;
                app.focus = .field;
            },
            .command_palette => {
                app.text.clearRetainingCapacity();
                app.row = 0;
                app.dialog = .commands;
                app.focus = .field;
            },
            .open_config => app.edit() catch |err| app.fail("The settings cannot be opened: {t}", .{err}),
            .reload_config => {
                if (app.problem) |p| app.gpa.free(p);
                app.problem = null;
                try app.reload();
            },
        }
        pane_send(app);
    }

    fn pane_send(app: *App) void {
        for (app.panes.items) |pane| pane.send();
    }

    fn leaves(p: Part, a: std.mem.Allocator, out: *std.ArrayList(*Pane)) !void {
        switch (p) {
            .pane => |pane| try out.append(a, pane),
            .split => |s| for (s.parts) |each| try leaves(each, a, out),
        }
    }

    fn openShown(app: *App, where: Where, program: ?[]const []const u8) void {
        app.openWith(where, program) catch |err| app.fail("No new terminal: {t}", .{err});
    }

    fn closeAsk(app: *App, ui: *Ui, what: @FieldType(Dialog, "close")) void {
        const tab = &app.tabs.items[app.current];
        const busy = app.config.confirm_close and for (app.panes.items) |pane| {
            if (if (what == .tab) tab.root.find(pane) == null else pane != tab.active) continue;
            if (pane.pty.guest() != null) break true;
        } else false;
        if (busy) {
            app.dialog = .{ .close = what };
            return;
        }
        if (what == .tab) app.closeTab(app.current) else app.close(tab.active);
        if (app.tabs.items.len == 0) ui.close();
    }

    /// Another window is another process, so that one cannot end the other.
    fn window(app: *App, ui: *Ui) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(ui.arena, try std.process.executablePathAlloc(app.io, ui.arena));
        try argv.appendSlice(ui.arena, app.command);
        const folder = app.active().pty.folder(ui.arena);
        const child = try app.gpa.create(std.process.Child);
        errdefer app.gpa.destroy(child);
        child.* = try std.process.spawn(app.io, .{ .argv = argv.items, .cwd = if (folder) |f| .{ .path = f } else .inherit });
        const Wait = struct {
            fn wait(gpa: std.mem.Allocator, io: std.Io, c: *std.process.Child) void {
                _ = c.wait(io) catch {};
                gpa.destroy(c);
            }
        };
        (try std.Thread.spawn(.{}, Wait.wait, .{ app.gpa, app.io, child })).detach();
    }

    /// Show text in the user's pager, in a tab of its own.
    fn pager(app: *App, ui: *Ui, text: []const u8, last: bool) void {
        const dir = if (std.c.getenv("XDG_RUNTIME_DIR")) |d| std.mem.span(d) else "/tmp";
        app.pagerIn(ui, text, last, dir) catch |err| app.fail("No pager: {t}", .{err});
    }

    fn pagerIn(app: *App, ui: *Ui, text: []const u8, last: bool, dir: []const u8) !void {
        var random: [8]u8 = undefined;
        app.io.random(&random);
        const file = try std.fmt.allocPrint(ui.arena, "{s}/vp-{x}", .{ dir, std.mem.readInt(u64, &random, .little) });
        try std.Io.Dir.cwd().writeFile(app.io, .{ .sub_path = file, .data = text, .flags = .{ .exclusive = true, .permissions = .fromMode(0o600) } });
        // Nobody but the pager has it from here on.
        const run_it = "exec 3<\"$1\"; rm -f \"$1\"; exec less -R $2 <&3";
        app.openShown(.tab, &.{ "/bin/sh", "-c", run_it, "sh", file, if (last) "+G" else "+g" });
    }

    fn edit(app: *App) !void {
        const file = app.file orelse return error.NoFile;
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(app.io, std.fs.path.dirname(file).?);
        cwd.writeFile(app.io, .{ .sub_path = file, .data = config_mod.TEMPLATE, .flags = .{ .exclusive = true } }) catch |err| if (err != error.PathAlreadyExists) return err;
        app.openShown(.tab, &.{ "/bin/sh", "-c", "exec ${VISUAL:-${EDITOR:-vi}} \"$1\"", "sh", file });
    }

    fn hint(app: *App, pane: *Pane, copy: bool) !void {
        pane.unhint();
        var h: Hints = .{ .arena = .init(app.gpa), .links = &.{}, .length = 1, .copy = copy };
        errdefer h.arena.deinit();
        h.links = try pane.screen.addresses(h.arena.allocator());
        const n = Hints.LETTERS.len;
        if (h.links.len == 0) {
            h.arena.deinit();
            return app.fail("There are no links on the screen.", .{});
        }
        h.links = h.links[0..@min(h.links.len, n * n)];
        if (h.links.len > n) h.length = 2;
        pane.hints = h;
        app.focus = .pane;
    }

    /// A key while letters are on the links.
    fn choose(app: *App, ui: *Ui, pane: *Pane, k: vp.ui.Keystroke) !void {
        if (k.phase == .release or vp.ui.keys.modifierOnly(k.key)) return;
        const h = &pane.hints.?;
        const letter = if (k.key.len == 1) std.ascii.toLower(k.key[0]) else 0;
        const hit = for (h.links, 0..) |l, i| {
            const name = h.name(i);
            if (h.typed == 0 and name[0] == letter or h.typed == 1 and name[0] == h.first and name[1] == letter) break l;
        } else return pane.unhint();
        h.typed += 1;
        h.first = letter;
        if (h.typed < h.length) return;
        if (h.copy) ui.copy(hit.address) else try app.follow(ui, hit.address);
        pane.unhint();
    }

    fn follow(app: *App, ui: *Ui, address: []const u8) !void {
        if (links.harmless(address)) return ui.openLink(address);
        app.shut();
        app.dialog = .{ .link = try app.gpa.dupe(u8, address) };
        ui.refresh();
    }

    fn go(app: *App, i: usize) void {
        app.current = i;
        app.tabs.items[i].marked = false;
        app.focus = .pane;
    }

    fn move(app: *App, from: usize, to: usize) void {
        const tab = app.tabs.orderedRemove(from);
        app.tabs.insertAssumeCapacity(to, tab);
        if (app.current == from) app.current = to else if (from < app.current and to >= app.current) app.current -= 1 else if (from > app.current and to <= app.current) app.current += 1;
    }

    /// To the closest terminal on this side.
    fn toward(app: *App, x: f32, y: f32) void {
        const tab = &app.tabs.items[app.current];
        tab.zoomed = false;
        const from = tab.active.bounds;
        var best: f32 = std.math.inf(f32);
        for (app.panes.items) |pane| {
            if (pane == tab.active or tab.root.find(pane) == null) continue;
            const b = pane.bounds;
            const dx = b.x + b.width / 2 - from.x - from.width / 2;
            const dy = b.y + b.height / 2 - from.y - from.height / 2;
            const ahead = if (x != 0) (if (x > 0) b.x - from.x - from.width else from.x - b.x - b.width) else if (y > 0) b.y - from.y - from.height else from.y - b.y - b.height;
            if (ahead < -1) continue;
            const far = ahead * 4 + @abs(if (x != 0) dy else dx);
            if (far < best) {
                best = far;
                tab.active = pane;
            }
        }
        app.focus = .pane;
    }

    fn strip(app: *App, ui: *Ui) !void {
        const list = ui.begin("tabs", .box, .{ .role = .tablist });
        defer ui.end();
        ui.dress(list, .tabs);
        list.props.name = "Terminals";
        const n = app.tabs.items.len;
        if (ui.pressed(list, "ArrowRight")) app.go((app.current + 1) % n);
        if (ui.pressed(list, "ArrowLeft")) app.go((app.current + n - 1) % n);
        var gone: ?usize = null;
        var moved: ?[2]usize = null;
        for (app.tabs.items, 0..) |*tab, i| {
            const node = ui.begin(tab.id, .box, .{ .role = .tab, .interactive = .clickable });
            defer ui.end();
            tab.node = node.id;
            const on: []const []const u8 = if (i == app.current) &.{"selected"} else &.{};
            const title = try app.titleOf(ui.arena, tab, i);
            node.props.name = title;
            node.props.states = on;
            node.props.tab_index = if (i == app.current) 0 else -1;
            ui.dress(node, .tab);
            var end = @min(title.len, 40);
            while (end < title.len and title[end] & 0xC0 == 0x80) end -= 1;
            const percent = if (tab.active.offer.percent()) |v| try std.fmt.allocPrint(ui.arena, "{d}%  ", .{v}) else if (tab.active.screen.progress) |p| (if (p.percent) |v| try std.fmt.allocPrint(ui.arena, "{d}%  ", .{v}) else "… ") else "";
            const label = w.text(ui, try std.fmt.allocPrint(ui.arena, "{s}{s}{s}{s}", .{ if (tab.marked) "● " else "", percent, title[0..end], if (end < title.len) "…" else "" }));
            label.props.states = on;
            ui.dress(label, .tab_label);
            if (ui.clicked(node)) {
                app.go(i);
                if (ui.clicks() == 2) try app.run(ui, .rename_tab);
            }
            if (ui.input.button) |b| if (b.now.which == .middle) if (ui.otherButton(node)) |o| {
                if (o.down) gone = i;
            };
            // Dragged over another one, it takes its place.
            if (ui.dragged(node)) |by| if (@abs(by[0]) > 4) for (app.tabs.items, 0..) |other, to| {
                if (to == i) continue;
                const f = if (ui.host.frame) |*f| f else break;
                const r = f.bounds(other.node) orelse continue;
                const x = ui.host.pointer[0];
                if (if (to > i) x > r.x + r.width / 2 and x < r.x + r.width else x < r.x + r.width / 2 and x > r.x) moved = .{ i, to };
            };
        }
        if (w.button(ui, "new", .{ .label = "New tab", .icon = .plus, .icon_only = true })) app.openShown(.tab, null);
        if (moved) |m| {
            app.move(m[0], m[1]);
            ui.refresh();
        }
        if (gone) |i| {
            app.go(i);
            app.closeAsk(ui, .tab);
        }
    }

    fn cellAt(app: *const App, pane: *const Pane, p: [2]f32) [2]u16 {
        const x = std.math.clamp((p[0] - app.config.padding[0]) / app.cell[0], 0, @as(f32, @floatFromInt(pane.size.cols -| 1)));
        const y = std.math.clamp((p[1] - app.config.padding[1]) / app.cell[1], 0, @as(f32, @floatFromInt(pane.size.rows -| 1)));
        return .{ @intFromFloat(x), @intFromFloat(y) };
    }

    /// Keys and the pointer. Returns the pointer to show.
    fn input(app: *App, ui: *Ui, pane: *Pane, area: *const Node) !vp.types.Cursor {
        const screen = pane.screen;
        if (ui.keystroke(area)) |k| {
            if (k.phase != .release) pane.touched = ui.time();
            if (pane.hints != null) {
                try app.choose(ui, pane, k);
            } else if (k.key.len > 0) {
                if (app.config.hide_mouse and k.text.len > 0) pane.typing = ui.host.pointer;
                try screen.press(.{
                    .name = k.key,
                    .text = k.text,
                    .plain = k.plain,
                    .shift = k.modifiers & Mod.shift != 0,
                    .control = k.modifiers & Mod.control != 0,
                    .alt = k.modifiers & Mod.alt != 0,
                    .meta = k.modifiers & Mod.meta != 0,
                    .phase = switch (k.phase) {
                        .press => .press,
                        .repeat => .repeat,
                        .release => .release,
                    },
                });
            } else if (!k.pasted) {
                try screen.say(k.text);
            } else if (!try screen.paste(k.text, !app.config.paste_protection)) {
                if (pane.paste) |old| app.gpa.free(old);
                pane.paste = null;
                pane.paste = try app.gpa.dupe(u8, k.text);
            }
        }
        pane.link = null;
        const box = if (ui.host.frame) |*f| f.bounds(area.id) orelse return .text else return .text;
        const place = ui.host.pointer;
        const pointer = [2]f32{ place[0] - box.x, place[1] - box.y };
        const pixels = [2]f32{ @max(0, (pointer[0] - app.config.padding[0]) * app.scale), @max(0, (pointer[1] - app.config.padding[1]) * app.scale) };
        const at = app.cellAt(pane, pointer);
        const held = ui.host.viewer.core.modifiers;
        // Whoever scrolls through the lines does not stop at a table that comes
        // under the pointer. Otherwise it is for the table, if there is one.
        if (held & Mod.control != 0 or pane.turning(ui)) try app.wheel(ui, pane, area);
        // Shift leaves the pointer to the user, as in other terminals.
        const theirs = screen.watched() and held & Mod.shift == 0;
        const C = screens.c;
        const changed = pane.at == null or pane.at.?[0] != at[0] or pane.at.?[1] != at[1];
        // Links show while Control is held.
        if (!theirs and held & Mod.control != 0 and !pane.held and pane.hints == null) if (ui.pointerIn(area)) |_| {
            for (try screen.addresses(ui.arena)) |l| if (l.covers(at[0], at[1])) {
                pane.link = l;
            };
        };
        if (ui.dragged(area)) |_| {
            if (!pane.held) {
                pane.held = true;
                pane.unhint();
                if (theirs) {
                    try screen.point(.press, C.GHOSTTY_MOUSE_BUTTON_LEFT, pixels, true);
                } else if (pane.link) |l| {
                    if (pane.opening) |old| app.gpa.free(old);
                    pane.opening = null;
                    pane.opening = try app.gpa.dupe(u8, l.address);
                } else if (held & Mod.shift != 0 and !screen.watched() and screen.selecting() and screen.anchor != null) {
                    screen.selectTo(at[0], at[1], false);
                } else screen.select(at[0], at[1], ui.clicks());
            } else if (changed) {
                if (pane.opening) |old| {
                    app.gpa.free(old);
                    pane.opening = null;
                    screen.select(at[0], at[1], 1);
                } else if (theirs) try screen.point(.motion, C.GHOSTTY_MOUSE_BUTTON_LEFT, pixels, true) else screen.selectTo(at[0], at[1], held & Mod.alt != 0);
            }
            pane.at = at;
        }
        if (pane.held and !theirs and ui.held(area) and pane.opening == null) {
            // Past the edge there is more.
            const by: isize = if (pointer[1] < 0) -1 else if (pointer[1] > box.height) 1 else 0;
            if (by != 0) {
                const far = if (by < 0) -pointer[1] else pointer[1] - box.height;
                screen.lines(by * @as(isize, @intFromFloat(1 + @min(20, far / 20))));
                screen.selectTo(at[0], at[1], held & Mod.alt != 0);
                ui.wake(40);
            }
        }
        if (pane.held and !ui.held(area)) {
            pane.held = false;
            if (pane.opening) |address| {
                pane.opening = null;
                defer app.gpa.free(address);
                try app.follow(ui, try ui.arena.dupe(u8, address));
            } else if (theirs) {
                try screen.point(.release, C.GHOSTTY_MOUSE_BUTTON_LEFT, pixels, false);
            } else if (app.config.copy_on_select != .false) if (try screen.selected(ui.arena)) |text| {
                ui.copySelected(text);
                if (app.config.copy_on_select == .clipboard) ui.copy(text);
            };
        }
        if (ui.input.button) |b| if (theirs or b.now.which == .middle) if (ui.otherButton(area)) |o| {
            if (theirs) {
                try screen.point(if (o.down) .press else .release, if (o.which == .middle) C.GHOSTTY_MOUSE_BUTTON_MIDDLE else C.GHOSTTY_MOUSE_BUTTON_RIGHT, pixels, o.down);
            } else if (o.down and app.config.middle_click == .@"primary-paste") {
                app.tabs.items[app.current].active = pane;
                app.focus = .pane;
                ui.pasteSelected();
            }
        };
        if (theirs and !pane.held) if (ui.pointerIn(area)) |_| {
            if (changed) try screen.point(.motion, 0, pixels, false);
            pane.at = at;
        };
        if (pane.typing) |from| {
            if (std.mem.eql(f32, &from, &place)) return .none;
            pane.typing = null;
        }
        if (pane.link != null) return .pointer;
        return shapeOf(screen.shape(), theirs);
    }

    // ── Drawing, after the page is laid out ───────────────────────────

    pub fn draw(app: *App, host: *vp.ui.Host, scale: f32) !void {
        for (app.left.items) |slot| host.viewer.pictures.remove(slot);
        app.left.clearRetainingCapacity();
        if (app.tabs.items.len == 0) return;
        if (app.asked) app.focus = .none;
        const tab = &app.tabs.items[app.current];
        for (app.panes.items) |pane| {
            if (if (tab.zoomed) pane == tab.active else tab.root.find(pane) != null) try draw_mod.pane(app, host, pane, scale);
        }
    }
};

fn shapeOf(shape: c_int, theirs: bool) vp.types.Cursor {
    const c = screens.c;
    return switch (shape) {
        c.GHOSTTY_MOUSE_SHAPE_TEXT, c.GHOSTTY_MOUSE_SHAPE_VERTICAL_TEXT => if (theirs) .default else .text,
        c.GHOSTTY_MOUSE_SHAPE_POINTER => .pointer,
        c.GHOSTTY_MOUSE_SHAPE_CROSSHAIR, c.GHOSTTY_MOUSE_SHAPE_CELL => .crosshair,
        c.GHOSTTY_MOUSE_SHAPE_GRAB => .grab,
        c.GHOSTTY_MOUSE_SHAPE_GRABBING => .grabbing,
        c.GHOSTTY_MOUSE_SHAPE_MOVE, c.GHOSTTY_MOUSE_SHAPE_ALL_SCROLL => .move,
        c.GHOSTTY_MOUSE_SHAPE_COL_RESIZE, c.GHOSTTY_MOUSE_SHAPE_EW_RESIZE, c.GHOSTTY_MOUSE_SHAPE_E_RESIZE, c.GHOSTTY_MOUSE_SHAPE_W_RESIZE => .ew_resize,
        c.GHOSTTY_MOUSE_SHAPE_ROW_RESIZE, c.GHOSTTY_MOUSE_SHAPE_NS_RESIZE, c.GHOSTTY_MOUSE_SHAPE_N_RESIZE, c.GHOSTTY_MOUSE_SHAPE_S_RESIZE => .ns_resize,
        c.GHOSTTY_MOUSE_SHAPE_NWSE_RESIZE, c.GHOSTTY_MOUSE_SHAPE_NW_RESIZE, c.GHOSTTY_MOUSE_SHAPE_SE_RESIZE => .nwse_resize,
        c.GHOSTTY_MOUSE_SHAPE_NESW_RESIZE, c.GHOSTTY_MOUSE_SHAPE_NE_RESIZE, c.GHOSTTY_MOUSE_SHAPE_SW_RESIZE => .nesw_resize,
        c.GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED, c.GHOSTTY_MOUSE_SHAPE_NO_DROP => .not_allowed,
        c.GHOSTTY_MOUSE_SHAPE_WAIT, c.GHOSTTY_MOUSE_SHAPE_PROGRESS => .wait,
        else => .default,
    };
}
