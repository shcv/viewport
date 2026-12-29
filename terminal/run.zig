//! Runs an app that is a WebAssembly module: asks what it may have, and shows it (specs/modules.md). It is a Viewport app itself, which has the
//! module's page inside its own. So the bar and the questions are always
//! outside of what the module can draw on. It keeps all grants: the module has
//! only names to ask for, and this answers.
const std = @import("std");
const vp = @import("viewport");
const c = std.c;
const package = @import("package.zig");
const grants = @import("grants.zig");
const child = @import("child.zig");
const broker = @import("broker.zig");
const command = @import("command.zig");
const complain = command.complain;
const Options = command.Options;
const Content = @import("content.zig").Content;
const Hosted = @import("hosted.zig").Hosted;
const sheets = @import("sheet.zig");
const Sheet = sheets.Sheet;
const Talk = @import("talk.zig").Talk;
const offers = @import("offers.zig");
const Allocator = std.mem.Allocator;
const Provider = grants.Provider;
const Token = vp.slots.TokenSlot;
const Ui = vp.ui.Ui;
const w = vp.widgets;
const forms = vp.forms;
const gpa = std.heap.c_allocator;

/// What is to run.
pub const Start = struct { app: command.Got, args: []const []const u8 = &.{}, content: ?*const Content = null };

/// For those who make apps. `mode` is info, pack or sign.
pub fn tool(a: Allocator, io: std.Io, mode: []const u8, args: []const []const u8) !u8 {
    return if (std.mem.eql(u8, mode, "info")) info(a, io, args) else make(a, io, args, mode[0] == 's');
}

// ── What to run ───────────────────────────────────────────────────────

const Loaded = struct {
    package: package.Package,
    /// The server, or empty for a file.
    from: []const u8,
    /// Where the program is that offered it, or empty.
    via: []const u8,
    /// What it is of an identity.
    origin: []const u8,
    /// Where its `grants.json` is, and in `data` what it keeps itself.
    home: []const u8,
    data: []const u8,
    /// What was decided before.
    record: ?grants.Record,
    /// Something to be careful about.
    warning: []const u8 = "",
};

fn load(a: Allocator, io: std.Io, got: command.Got, offered: ?c.pid_t) !Loaded {
    const app = got.name;
    const remote = got.from.len > 0;
    const from = got.from;
    var origin: []const u8 = from;
    const module = got.bytes;
    const name = std.fs.path.stem(app);
    const p = package.read(a, module, if (name.len > 0) package.clean(a, name, 60) catch "App" else "App") catch |err| return switch (err) {
        error.NotAModule => complain("{s} is not a WebAssembly module", .{app}),
        error.BadSignature => complain("the signature of {s} is wrong. It was changed after someone signed it", .{app}),
        error.BadAbout => complain("what {s} says about itself cannot be read", .{app}),
        else => complain("{s} is damaged", .{app}),
    };
    var via: []const u8 = "";
    if (offered) |group| {
        const at = offers.origin(a, group) catch return complain("it is not clear where this app is from", .{});
        const o = if (at.ssh) |pid| offers.through(a, pid) catch return complain("it is not clear which computer this app is from", .{}) else at;
        origin = o.id;
        via = o.words;
    } else
    // Whoever can write the file is the publisher.
    if (!remote and p.key == null) origin = try std.fmt.allocPrint(a, "file:{s}", .{try grants.absolute(a, app)});
    const base: []const u8 = if (c.getenv("XDG_DATA_HOME")) |d| std.mem.span(d) else try grants.absolute(a, "~/.local/share");
    const all = try std.fmt.allocPrint(a, "{s}/viewport/apps", .{base});
    const id = package.identity(&p, origin);
    const home = try std.fmt.allocPrint(a, "{s}/{s}", .{ all, std.fmt.bytesToHex(id[0..16].*, .lower) });
    var out: Loaded = .{ .package = p, .from = from, .via = via, .origin = origin, .home = home, .data = try std.fmt.allocPrint(a, "{s}/data", .{home}), .record = recordAt(a, io, home) };
    if (out.record == null) out.warning = try imitates(a, io, all, &out);
    return out;
}

fn recordAt(a: Allocator, io: std.Io, home: []const u8) ?grants.Record {
    const file = std.fmt.allocPrint(a, "{s}/grants.json", .{home}) catch return null;
    const text = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(1 << 20)) catch return null;
    return std.json.parseFromSliceLeaky(grants.Record, a, text, .{ .ignore_unknown_fields = true }) catch null;
}

/// Whether another app of this name came from the same place.
fn imitates(a: Allocator, io: std.Io, all: []const u8, l: *const Loaded) ![]const u8 {
    if (std.mem.startsWith(u8, l.origin, "file:")) return "";
    var dir = std.Io.Dir.cwd().openDir(io, all, .{ .iterate = true }) catch return "";
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        const old = recordAt(a, io, try std.fmt.allocPrint(a, "{s}/{s}", .{ all, e.name })) orelse continue;
        if (!std.mem.eql(u8, old.name, l.package.about.name) or !std.mem.eql(u8, old.from, l.origin)) continue;
        return if (l.package.key == null) "The app of this name that you ran before was signed. This one is not." else "The app of this name that you ran before was signed with another key, or not at all.";
    }
    return "";
}

fn remember(a: Allocator, io: std.Io, l: *const Loaded, given: []const Provider) !void {
    try broker.makeAll(l.home);
    const wants = l.package.about.wants;
    const list = try a.alloc(grants.Record.Grant, wants.len);
    for (list, wants, given) |*to, want, p| to.* = .{ .want = want.name, .interface = want.interface, .provider = try p.write(a) };
    const record: grants.Record = .{
        .name = l.package.about.name,
        .key = if (l.package.key) |k| try a.dupe(u8, &std.fmt.bytesToHex(k, .lower)) else "",
        .from = l.origin,
        .hash = try a.dupe(u8, &std.fmt.bytesToHex(l.package.hash, .lower)),
        .grants = list,
    };
    const text = try std.json.Stringify.valueAlloc(a, record, .{ .whitespace = .indent_2 });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/grants.json", .{l.home}), .data = text });
}

const Known = struct { given: []Provider, all: bool };

/// What each want gets, as far as the user said so now or before. `all` is
/// whether nothing needs a question.
fn decide(a: Allocator, l: *const Loaded, o: *const Options, content: bool) !Known {
    const wants = l.package.about.wants;
    const out = try a.alloc(Provider, wants.len);
    // Without a signature, only the same file is surely the same app.
    const same = if (l.record) |*r| l.package.key != null or std.mem.eql(u8, r.hash, &std.fmt.bytesToHex(l.package.hash, .lower)) else false;
    var all = true;
    for (out, wants) |*to, *want| {
        const of = grants.interfaceOf(want);
        to.* = grants.usual(of, l.from, l.via.len > 0, content);
        // Whoever starts a program expects it to be part of what it shows.
        var known = of == null or to.* == .offered or to.* == .given;
        // A file that the user names now is the one.
        if (to.* != .given) if (l.record) |*r| if (r.find(a, want)) |p| {
            // The program, or a file, may not be there this time.
            if ((p != .offered or l.via.len > 0) and p != .given) {
                to.* = p;
                known = same or p == .offered;
            }
        };
        if (!known) all = false;
    }
    const answered = try a.alloc(bool, wants.len);
    @memset(answered, false);
    for (o.given.items) |g| {
        var at: ?usize = null;
        for (wants, 0..) |*want, i| if (if (g.of) |of| grants.interfaceOf(want) == of else std.mem.eql(u8, want.name, g.want)) {
            if (at != null) return complain("it wants more than one of this kind. Say --grant {s}={s} or another name", .{ want.name, g.what });
            at = i;
        };
        const i = at orelse return if (g.of) |of| complain("it does not want {s}", .{switch (of) {
            .files => "files",
            .camera => "a camera",
            .net => "the network",
            .program => "a program",
            .content => "a file to show",
        }}) else complain("it has no want \"{s}\". See vp --info", .{g.want});
        out[i] = grants.read(a, grants.interfaceOf(&wants[i]) orelse return complain("this version of vp has nothing for {s}", .{wants[i].name}), g.what) catch |err| return switch (err) {
            error.OtherKind => complain("{s} is for another kind of want than {s}", .{ g.what, wants[i].name }),
            error.BadColor => complain("a color looks like #4080c0", .{}),
            error.BadHost => complain("these are not names of servers: {s}", .{g.what}),
            else => complain("what is {s}? See vp --help", .{g.what}),
        };
        if (sheets.missing(a, out[i])) return complain("{s}: there is no such file or folder", .{g.what});
        answered[i] = true;
    }
    if (!all) all = for (answered) |yes| {
        if (!yes) break false;
    } else true;
    return .{ .given = out, .all = all };
}

/// In the pane behind `conn`.
pub fn run(a: Allocator, io: std.Io, o: *const Options, s: Start, conn: *vp.transport.Conn) !u8 {
    const l = try load(a, io, s.app, o.offered);
    const known = try decide(a, &l, o, s.content != null);
    const engine = try @import("apps.zig").engine(a, io) orelse return complain("vp-module is missing. It belongs beside vp", .{});
    const self = try Shell.create(io, conn, &l, &s, engine, known.given);
    defer self.destroy();
    if (o.offered != null) self.talk = .init(0, 1);
    if (o.ask or !(known.all or o.yes)) try self.ask() else try self.begin();
    try self.live();
    return self.code;
}

// ── The shell around the app ──────────────────────────────────────────

const Shell = struct {
    io: std.Io,
    conn: *vp.transport.Conn,
    app: *const Loaded,
    /// What it has now.
    given: []Provider,
    given_arena: std.heap.ArenaAllocator,
    proxy: *vp.proxy.Proxy = undefined,
    clock: vp.platform.Timer,
    /// Has something to read when a thread has news, or a signal came.
    pipe: [2]c.fd_t,
    program: []const u8,
    start: *const Start,
    hosted: Hosted,
    /// To the program that offered it, whatever becomes of the app.
    talk: ?Talk = null,
    /// The questions, while they are open.
    sheet: ?Sheet = null,
    keep: bool = true,
    /// When the questions came up.
    asked: ?f64 = null,
    done: bool = false,
    code: u8 = 0,

    var signaled: c.fd_t = -1;

    fn onSignal(_: c.SIG) callconv(.c) void {
        _ = c.write(signaled, "q", 1);
    }

    fn create(io: std.Io, conn: *vp.transport.Conn, l: *const Loaded, s: *const Start, program: []const u8, given: []const Provider) !*Shell {
        const self = try gpa.create(Shell);
        errdefer gpa.destroy(self);
        self.* = .{ .io = io, .conn = conn, .app = l, .given = &.{}, .given_arena = .init(gpa), .clock = .start(), .pipe = undefined, .program = program, .start = s, .hosted = undefined };
        try self.keepGiven(given);
        if (c.pipe2(&self.pipe, .{ .CLOEXEC = true, .NONBLOCK = true }) != 0) return error.System;
        self.hosted = .{ .poke = .{ .pipe = self.pipe[1] } };
        signaled = self.pipe[1];
        // Folders that are only for now have to be deleted, whatever ends this.
        var action: c.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
        for ([_]c.SIG{ .INT, .TERM, .HUP }) |sig| _ = c.sigaction(sig, &action, null);
        action.handler = .{ .handler = c.SIG.IGN };
        _ = c.sigaction(.PIPE, &action, null);
        self.proxy = try .create(gpa, .{ .width = 0, .height = 0, .time = 0 }, self, build);
        // The tab says which app it is.
        if (c.isatty(1) != 0) {
            const name = try std.fmt.allocPrint(gpa, "\x1b]2;{s}\x07", .{l.package.about.name});
            defer gpa.free(name);
            _ = c.write(1, name.ptr, name.len);
        }
        return self;
    }

    fn destroy(self: *Shell) void {
        self.hosted.deinit(self.proxy);
        if (self.sheet) |*s| s.deinit();
        self.proxy.destroy();
        if (self.talk) |*k| k.close();
        self.given_arena.deinit();
        signaled = -1;
        for (self.pipe) |fd| _ = c.close(fd);
        gpa.destroy(self);
    }

    fn keepGiven(self: *Shell, given: []const Provider) !void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const own = try arena.allocator().alloc(Provider, given.len);
        for (own, given) |*to, p| to.* = try p.dupe(arena.allocator());
        self.given_arena.deinit();
        self.given_arena = arena;
        self.given = own;
    }

    fn ask(self: *Shell) !void {
        if (self.sheet) |*s| s.deinit();
        self.sheet = null;
        self.sheet = try .init(gpa, self.io, self.app.package.about.wants, self.app.from, self.app.via, self.given);
        self.asked = null;
    }

    fn begin(self: *Shell) !void {
        const l = self.app;
        self.hosted.halt(self.proxy);
        try self.hosted.begin(.{
            .program = self.program,
            .module = l.package.module,
            .wants = l.package.about.wants,
            .from = l.from,
            .own = l.data,
            .args = self.start.args,
            .content = self.start.content,
            .talk = if (self.talk) |*k| k else null,
        }, self.given);
    }

    fn live(self: *Shell) !void {
        const p = self.proxy;
        const session = &p.session;
        try p.start();
        while (true) {
            try self.hosted.write();
            self.conn.send(session.out.items) catch return;
            session.out.clearRetainingCapacity();
            if (self.done) return;
            var fds = [_]c.pollfd{ .{ .fd = self.conn.fd, .events = c.POLL.IN, .revents = 0 }, .{ .fd = self.pipe[0], .events = c.POLL.IN, .revents = 0 } };
            const n = c.poll(&fds, 2, if (p.wait()) |ms| @intFromFloat(@min(60_000, @ceil(ms))) else -1);
            session.view.time = @as(f64, @floatFromInt(self.clock.read())) / 1e6;
            if (n < 0) {
                if (c.errno(n) == .INTR) continue;
                return error.System;
            }
            if (n == 0) try p.step(.frame);
            if (fds[1].revents != 0) {
                var buffer: [256]u8 = undefined;
                while (true) {
                    const got = c.read(self.pipe[0], &buffer, buffer.len);
                    if (got <= 0) break;
                    if (std.mem.indexOfScalar(u8, buffer[0..@intCast(got)], 'q') != null) return;
                }
                if (try self.hear()) try p.step(.none) else try p.refresh();
            }
            if (fds[0].revents != 0) {
                const m = (self.conn.receive(gpa) catch null) orelse return;
                defer gpa.free(m.payload);
                try p.receive(m.header, m.payload);
                try p.refresh();
            }
        }
    }

    /// Take what the module sent. Returns whether the shell has to change.
    fn hear(self: *Shell) !bool {
        const h = try self.hosted.hear(self.proxy);
        if (self.hosted.ended != null) self.code = 1;
        return h.news;
    }

    // ── What the user sees ────────────────────────────────────────────

    fn build(ctx: *anyopaque, ui: *Ui) void {
        const self: *Shell = @ptrCast(@alignCast(ctx));
        self.page(ui) catch |err| ui.fail(err);
    }

    fn page(self: *Shell, ui: *Ui) !void {
        const top = ui.begin("shell", .box, .{ .direction = .column, .flex = 1, .@"align" = .stretch, .background = .token(Token.surface) });
        _ = top;
        defer ui.end();
        if (self.hosted.source == null and self.hosted.ended == null) return self.question(ui);
        try self.strip(ui);
        if (self.hosted.source) |s| {
            // It gets its size from this, and only then shows something.
            self.proxy.mount(ui, "app", s, .{}).props.name = self.app.package.about.name;
        } else try self.over(ui);
        if (self.sheet != null) try self.change(ui);
    }

    /// Always there and always the same, so that it is known what is not part
    /// of the app.
    fn strip(self: *Shell, ui: *Ui) !void {
        const about = &self.app.package.about;
        const bar = ui.begin("bar", .box, .{ .direction = .row, .@"align" = .center, .gap = 10, .padding = .{ .sides = .{ 2, 6, 2, 12 } }, .border = .{ .width = .{ .sides = .{ 0, 0, 1, 0 } }, .color = .token(Token.border) }, .background = .token(Token.surface_raised), .role = .group });
        bar.props.name = "About this app";
        defer ui.end();
        const name = w.text(ui, about.name);
        ui.look(name).weight = .semibold;
        const starts = self.hosted.source != null and !self.hosted.ready();
        sheets.quiet(ui, if (starts) "Starting…" else try self.origin(ui.arena));
        ui.look(ui.add("space", .box, .{})).flex = 1;
        if (self.hosted.broker) |b| {
            if (b.watching()) {
                const on = w.text(ui, "● Camera on");
                ui.look(on).color = .token(Token.error_token);
            }
            var missed = false;
            for (0..about.wants.len) |i| missed = missed or b.refused(i);
            if (about.wants.len > 0) {
                const node = w.buttonNode(ui, "permissions", .{ .label = if (missed) "Permissions: it wants more" else "Permissions", .flat = true, .selected = missed });
                if (ui.clicked(node)) try self.ask();
            }
        }
        if (w.button(ui, "close", .{ .label = "Close", .flat = true })) self.done = true;
    }

    /// "from notes.example, signed with 12ab ..."
    fn origin(self: *Shell, a: Allocator) ![]const u8 {
        const l = self.app;
        const from = if (l.from.len > 0) try std.fmt.allocPrint(a, "from {s}, ", .{l.from}) else if (l.via.len > 0) try std.fmt.allocPrint(a, "from {s}, ", .{l.via}) else "from a file, ";
        return if (l.package.key) |k| std.fmt.allocPrint(a, "{s}signed with {s}", .{ from, &package.fingerprint(k) }) else std.fmt.allocPrint(a, "{s}not signed", .{from});
    }

    fn question(self: *Shell, ui: *Ui) !void {
        const about = &self.app.package.about;
        const l = self.app;
        const wide = @min(620, ui.host.view.width);
        const area = w.area(ui, "question", 0);
        ui.look(area.content).@"align" = .center;
        const box = ui.begin("sheet", .box, .{ .direction = .column, .gap = 10, .padding = .{ .uniform = 20 }, .role = .group });
        box.props.name = "What it may have";
        ui.look(box).width = .{ .number = wide };
        _ = w.heading(ui, try std.fmt.allocPrint(ui.arena, "Run {s}?", .{about.name}));
        if (about.about.len > 0) sheets.quiet(ui, try std.fmt.allocPrint(ui.arena, "“{s}”", .{about.about}));
        try self.who(ui);
        if (l.warning.len > 0) sheets.careful(ui, "warning", l.warning);
        var form = forms.begin(ui, "wants");
        try self.sheet.?.build(ui, &form);
        sheets.quiet(ui, "It gets nothing else of this computer. You can change this while it runs.");
        if (w.checkbox(ui, "keep", .{ .label = "Remember this for this app", .checked = self.keep })) self.keep = !self.keep;
        // What was typed before this came up is no answer to it.
        const now = ui.time() orelse 0;
        if (self.asked == null) self.asked = now;
        const ready = now - self.asked.? >= 500;
        if (!ready) ui.wake(500 - (now - self.asked.?));
        const wanted = ui.state("wanted", bool, false);
        const go = wanted.*;
        wanted.* = false;
        const done = form.finish(go);
        ui.end();
        area.end();
        // The buttons stay in view, below what scrolls.
        {
            _ = ui.begin("buttons", .box, .{ .direction = .column, .@"align" = .center, .border = .{ .width = .{ .sides = .{ 1, 0, 0, 0 } }, .color = .token(Token.border) }, .background = .token(Token.surface_raised) });
            defer ui.end();
            // Beside the button that it is about, and never out of sight.
            if (self.sheet.?.risk(ui.arena) catch null) |text| {
                const said = ui.begin("said", .box, .{ .direction = .column, .padding = .{ .sides = .{ 10, 20, 0, 20 } } });
                ui.look(said).width = .{ .number = wide };
                sheets.careful(ui, "risk", text);
                ui.end();
            }
            const inner = ui.begin("inner", .box, .{ .direction = .row, .justify = .end, .gap = 8, .padding = .{ .sides = .{ 10, 20, 10, 20 } } });
            defer ui.end();
            ui.look(inner).width = .{ .number = wide };
            if (w.button(ui, "cancel", .{ .label = "Cancel" })) {
                self.done = true;
                self.code = 1;
            }
            if (w.button(ui, "run", .{ .label = "Run", .primary = true }) and ready) {
                wanted.* = true;
                ui.refresh();
            }
        }
        if (done) {
            try self.take(ui.arena);
            self.begin() catch |err| {
                self.hosted.ended = try std.fmt.allocPrint(gpa, "it could not be started ({t})", .{err});
            };
            ui.refresh();
        }
        try self.browse(ui);
    }

    /// Who made it, as far as anything shows it.
    fn who(self: *Shell, ui: *Ui) !void {
        const l = self.app;
        const a = ui.arena;
        const box = ui.begin("who", .box, .{ .direction = .column, .gap = 2 });
        _ = box;
        defer ui.end();
        _ = w.text(ui, if (l.from.len > 0) try std.fmt.allocPrint(a, "From the server {s}", .{l.from}) else if (l.via.len > 0) try std.fmt.allocPrint(a, "From {s}", .{l.via}) else "From a file on this computer");
        _ = w.text(ui, if (l.package.key) |k| try std.fmt.allocPrint(a, "Signed with the key {s}, which {s}", .{ &package.fingerprint(k), if (l.record != null) "is the same as before" else "is new to you" }) else "Nobody signed it");
        if (l.package.about.publisher.len > 0) sheets.quiet(ui, try std.fmt.allocPrint(a, "It says that it is by “{s}”.", .{l.package.about.publisher}));
    }

    /// The same questions while it runs.
    fn change(self: *Shell, ui: *Ui) !void {
        const d = w.dialog(ui, "change", "What it may have", @min(620, ui.host.view.width - 16));
        const area = w.area(ui, "all", 10);
        ui.look(area.node).height = .{ .number = @min(420, @max(120, ui.host.view.height - 180)) };
        var form = forms.begin(ui, "wants");
        try self.sheet.?.build(ui, &form);
        if (w.checkbox(ui, "keep", .{ .label = "Remember this for this app", .checked = self.keep })) self.keep = !self.keep;
        var over_now = ui.dismissed(d);
        // The buttons stay in view, below what scrolls.
        const wanted = ui.state("wanted", bool, false);
        const go = wanted.*;
        wanted.* = false;
        const done = form.finish(go);
        area.end();
        if (self.sheet.?.risk(ui.arena) catch null) |text| sheets.careful(ui, "risk", text);
        {
            _ = ui.begin(null, .box, .{ .direction = .row, .justify = .end, .gap = 8 });
            defer ui.end();
            if (w.button(ui, "cancel", .{ .label = "Cancel" })) over_now = true;
            if (w.button(ui, "apply", .{ .label = "Apply", .primary = true })) {
                wanted.* = true;
                ui.refresh();
            }
        }
        ui.end();
        try self.browse(ui);
        if (done) {
            try self.take(ui.arena);
            if (self.hosted.broker) |b| for (self.given, 0..) |p, i| try b.set(i, p);
        } else if (over_now) {
            self.sheet.?.deinit();
            self.sheet = null;
            ui.refresh();
        }
    }

    fn browse(self: *Shell, ui: *Ui) !void {
        if (self.sheet) |*s| try s.browse(ui);
    }

    /// What the sheet says counts from now on.
    fn take(self: *Shell, a: Allocator) !void {
        const s = &self.sheet.?;
        const given = try a.alloc(Provider, s.rows.len);
        for (given, 0..) |*to, i| to.* = try s.provider(a, i);
        try self.keepGiven(given);
        if (self.keep) remember(a, self.io, self.app, self.given) catch |err| std.log.warn("this is not remembered: {t}", .{err});
        s.deinit();
        self.sheet = null;
    }

    fn over(self: *Shell, ui: *Ui) !void {
        const box = ui.begin("over", .box, .{ .direction = .column, .gap = 10, .padding = .{ .uniform = 20 }, .role = .status });
        defer ui.end();
        const text = try package.clean(ui.arena, self.hosted.ended.?, 300);
        box.props.name = text;
        _ = w.heading(ui, try std.fmt.allocPrint(ui.arena, "{s} has stopped", .{self.app.package.about.name}));
        _ = w.text(ui, try std.fmt.allocPrint(ui.arena, "Because {s}.", .{text}));
        {
            _ = w.row(ui, 8);
            defer ui.end();
            if (w.button(ui, "again", .{ .label = "Run it again", .primary = true })) {
                self.code = 0;
                self.begin() catch |err| {
                    self.hosted.ended = try std.fmt.allocPrint(gpa, "it could not be started ({t})", .{err});
                };
                ui.refresh();
            }
            if (w.button(ui, "leave", .{ .label = "Close" })) self.done = true;
        }
    }
};

// ── For those who make apps ───────────────────────────────────────────

fn info(a: Allocator, io: std.Io, args: []const []const u8) !u8 {
    if (args.len != 1) return complain("vp --info APP", .{});
    var apps: @import("apps.zig").Apps = try .load(a, io);
    const l = try load(a, io, try command.get(a, io, (try apps.find(args[0])) orelse args[0]), null);
    const about = &l.package.about;
    var out: std.Io.Writer.Allocating = .init(a);
    const o = &out.writer;
    try o.print("{s}{s}{s}\n", .{ about.name, if (about.version.len > 0) " " else "", about.version });
    if (about.about.len > 0) try o.print("  \"{s}\"\n", .{about.about});
    if (about.publisher.len > 0) try o.print("  says that it is by \"{s}\"\n", .{about.publisher});
    if (l.package.key) |k| try o.print("  signed with {s}\n", .{&package.fingerprint(k)}) else try o.writeAll("  not signed\n");
    if (l.from.len > 0) try o.print("  from {s}\n", .{l.from});
    if (l.warning.len > 0) try o.print("  {s}\n", .{l.warning});
    if (about.opens.len > 0) try o.print("  shows {s}\n", .{try std.mem.join(a, ", ", about.opens)});
    if (about.wants.len == 0) try o.writeAll("  wants nothing\n");
    for (about.wants) |*want| {
        try o.print("  wants {s} ({s}{s})", .{ want.name, want.interface, if (want.optional) ", works without" else "" });
        if (want.why.len > 0) try o.print(": \"{s}\"", .{want.why});
        const before = if (l.record) |*r| r.find(a, want) else null;
        try o.print("\n      {s}: {s}\n", .{ if (before != null) "gets" else "would get", try (before orelse grants.usual(grants.interfaceOf(want), l.from, false, true)).words(a, l.from) });
    }
    if (l.record != null) try o.print("  keeps its things in {s}\n", .{l.data});
    try std.Io.File.stdout().writeStreamingAll(io, out.written());
    return 0;
}

fn make(a: Allocator, io: std.Io, args: []const []const u8, signing: bool) !u8 {
    var file: []const u8 = "";
    var to: []const u8 = "";
    var about: []const u8 = "";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const place = if (std.mem.eql(u8, args[i], "-o")) &to else if (!signing and std.mem.eql(u8, args[i], "--about")) &about else {
            if (file.len > 0 or args[i].len == 0 or args[i][0] == '-') return complain("what is {s}? See vp --help", .{args[i]});
            file = args[i];
            continue;
        };
        i += 1;
        if (i == args.len) return complain("{s} needs a file after it", .{args[i - 1]});
        place.* = args[i];
    }
    if (file.len == 0 or (!signing and about.len == 0)) return complain("{s}", .{if (signing) "vp --sign APP.wasm [-o OUT.wasm]" else "vp --pack APP.wasm --about app.json [-o OUT.wasm]"});
    const cwd = std.Io.Dir.cwd();
    const module = cwd.readFileAlloc(io, file, a, .limited(package.MOST)) catch |err| return complain("{s} cannot be read: {t}", .{ file, err });
    const made = made: {
        if (signing) {
            // It says who, so it has to say what.
            const p = package.read(a, module, "") catch |err| if (err == error.BadSignature) null else return complain("{s}: {t}", .{ file, err });
            if (p != null and p.?.about.name.len == 0) return complain("{s} does not say what it is. First use vp --pack", .{file});
            break :made package.sign(a, module, try publisher(a, io)) catch |err| return complain("{s}: {t}", .{ file, err });
        }
        const text = cwd.readFileAlloc(io, about, a, .limited(1 << 20)) catch |err| return complain("{s} cannot be read: {t}", .{ about, err });
        break :made package.pack(a, module, text) catch |err| return switch (err) {
            error.BadAbout => complain("{s} needs a \"name\", its \"opens\" types such as image/png, and each of \"wants\" a \"name\" and an \"interface\" of small letters, digits and -", .{about}),
            error.NotAModule => complain("{s} is not a WebAssembly module", .{file}),
            else => complain("{s}: {t}", .{ file, err }),
        };
    };
    const out = if (to.len > 0) to else file;
    // Whole or not at all, since it may replace the only one.
    const part = try std.fmt.allocPrint(a, "{s}.part", .{out});
    try cwd.writeFile(io, .{ .sub_path = part, .data = made });
    try cwd.rename(part, cwd, out, io);
    return 0;
}

/// The key of whoever uses this computer. Made once.
fn publisher(a: Allocator, io: std.Io) !std.crypto.sign.Ed25519.KeyPair {
    const Pair = std.crypto.sign.Ed25519.KeyPair;
    const base: []const u8 = if (c.getenv("XDG_CONFIG_HOME")) |d| std.mem.span(d) else try grants.absolute(a, "~/.config");
    const dir = try std.fmt.allocPrint(a, "{s}/viewport", .{base});
    const path = try std.fmt.allocPrintSentinel(a, "{s}/publisher.key", .{dir}, 0);
    if (std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1024))) |text| {
        var seed: [Pair.seed_length]u8 = undefined;
        const digits = std.mem.trim(u8, text, " \n");
        if (digits.len != seed.len * 2) return complain("{s} is damaged", .{path});
        _ = std.fmt.hexToBytes(&seed, digits) catch return complain("{s} is damaged", .{path});
        return .generateDeterministic(seed);
    } else |err| if (err != error.FileNotFound) return complain("{s} cannot be read: {t}", .{ path, err });
    try broker.makeAll(dir);
    var seed: [Pair.seed_length]u8 = undefined;
    try io.randomSecure(&seed);
    const fd = c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
    if (fd < 0) return complain("{s} cannot be written", .{path});
    defer _ = c.close(fd);
    try child.writeAll(fd, &std.fmt.bytesToHex(seed, .lower) ++ "\n");
    const pair: Pair = try .generateDeterministic(seed);
    std.debug.print("Made your key {s} in {s}. Whoever has this file can sign as you, and without it nobody can sign updates.\n", .{ &package.fingerprint(pair.public_key.toBytes()), path });
    return pair;
}
