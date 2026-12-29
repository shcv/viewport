//! `vp [OPTIONS] THING [ARGUMENTS]`: shows a thing. That is an app by its name,
//! a module, or any other file, from here, another program or an address. What
//! it is decides which app shows it.
const std = @import("std");
const vp = @import("viewport");
const c = std.c;
const marks = vp.marks;
const kinds = @import("kinds.zig");
const grants = @import("grants.zig");
const child = @import("child.zig");
const net = @import("net.zig");
const package = @import("package.zig");
const table = @import("show.zig");
const Apps = @import("apps.zig").Apps;
const Content = @import("content.zig").Content;
const Allocator = std.mem.Allocator;

/// Without a window, for servers.
pub const small = @hasDecl(@import("root"), "SMALL");

const HELP =
    \\vp [OPTIONS] THING [ARGUMENTS] - show a thing, or run an app
    \\
    \\  vp                           a terminal
    \\  vp terminal htop             a terminal with this program in it
    \\  vp photo.jpg                 a file, in the app for what it is
    \\  docker ps --format json | vp what another program prints
    \\  vp notes.wasm                an app that is a WebAssembly module
    \\  vp https://apps.example/notes.wasm
    \\  vp notes --today             an app by its name. What comes after it is for the app
    \\
    \\In a terminal of vp, a file shows among the lines, also over SSH, and an app takes
    \\the place of the lines. Elsewhere there is a window.
    \\
    \\  --full                       a file too takes the place of the lines
    \\
    \\What an app gets. It wants things by name, and `vp --info APP` lists them:
    \\  --grant NAME=WHAT            for one of these names
    \\  --dir, --camera, --net, --program, --file WHAT
    \\                               for the only one of this kind
    \\    dir:     PATH, PATH,write, own, temporary, none
    \\    camera:  a picture or video file, #rrggbb, /dev/video0, command:LINE, none
    \\             The command writes raw RGBA pictures of {width} by {height}
    \\    net:     server, HOST,HOST, internet, replies:FOLDER, none
    \\    program: a command. What it writes is for the app, and what it reads is from it:
    \\             messages, each with its length before it (4 bytes, little-endian)
    \\  --yes                        do not ask, and give what is remembered or else the usual:
    \\                               a folder of its own, its own server, and nothing more
    \\  --ask                        ask even if everything is known
    \\
    \\Over SSH, an app runs where the terminal is and --program where vp is.
    \\
    \\Names and defaults are in ~/.config/viewport/vp.conf:
    \\  app = notes ~/apps/notes.wasm
    \\  open = image/* picture
    \\Apps that come with vp: terminal, table (see vp table --help), picture, pdf
    \\
    \\To make apps:
    \\  vp --info APP                what it says about itself, who signed it, and what it wants
    \\  vp --pack APP.wasm --about app.json [-o OUT.wasm]
    \\  vp --sign APP.wasm [-o OUT.wasm]
    \\                               with your key, which is made the first time:
    \\                               ~/.config/viewport/publisher.key
    \\
;

pub const Options = struct {
    given: std.ArrayList(Given) = .empty,
    yes: bool = false,
    ask: bool = false,
    full: bool = false,
    /// The process group of a program that offers it. It is behind the standard
    /// input and output. Only the terminal says so.
    offered: ?c.pid_t = null,
    thing: ?[]const u8 = null,
    args: []const []const u8 = &.{},

    /// `want` is a name, or else `of` a kind.
    pub const Given = struct { want: []const u8 = "", of: ?grants.Interface = null, what: []const u8 };
};

pub const Outcome = union(enum) {
    /// It is done, with this result.
    code: u8,
    /// It is the terminal, with this program.
    terminal: []const []const u8,
    /// It needs a window, in whose terminal the same should run again.
    window: []const []const u8,
};

/// What there is to show, once it is here.
pub const Got = struct {
    /// As it was named.
    name: []const u8,
    /// The server, or empty.
    from: []const u8 = "",
    bytes: []const u8,
};

/// Something that the user can put right.
pub fn complain(comptime format: []const u8, args: anytype) error{Said} {
    std.debug.print("vp: " ++ format ++ "\n", args);
    return error.Said;
}

/// `conn` is a pane to show it in, if not the one that this runs in.
pub fn run(a: Allocator, io: std.Io, args: []const []const u8, conn: ?vp.transport.Conn) !Outcome {
    return go(a, io, args, conn) catch |err| if (err == error.Said) .{ .code = 1 } else err;
}

fn is(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn go(a: Allocator, io: std.Io, args: []const []const u8, conn: ?vp.transport.Conn) !Outcome {
    if (args.len > 0) {
        if (is(args[0], "--help") or is(args[0], "-h")) {
            try std.Io.File.stdout().writeStreamingAll(io, HELP);
            return .{ .code = 0 };
        }
        for ([_][]const u8{ "--info", "--pack", "--sign" }) |mode| if (is(args[0], mode))
            return if (small) complain("{s} needs the whole vp", .{mode}) else .{ .code = try @import("run.zig").tool(a, io, mode[2..], args[1..]) };
    }
    const o = try parse(a, args);
    const thing = o.thing orelse {
        // Something that another program prints, or a file.
        if (!piped()) return .{ .terminal = &.{} };
        return show(a, io, &o, try input(a, io), args, conn);
    };
    if (is(thing, "terminal")) return .{ .terminal = o.args };
    if (is(thing, "table")) return .{ .code = try table.run(a, io, o.args, null) };
    if (is(thing, "-")) return show(a, io, &o, try input(a, io), args, conn);
    var apps: Apps = try .load(a, io);
    if (try apps.find(thing)) |place| return module(a, io, &o, try get(a, io, place), args, conn);
    // A long table does not have to be here at once.
    for (o.args) |arg| if (is(arg, "--live") or is(arg, "--every")) return .{ .code = try table.run(a, io, args[args.len - o.args.len - 1 ..], null) };
    const got = try get(a, io, thing);
    if (std.mem.startsWith(u8, got.bytes, "\x00asm")) return module(a, io, &o, got, args, conn);
    return show(a, io, &o, got, args, conn);
}

/// Everything after the thing is for it.
pub fn parse(a: Allocator, args: []const []const u8) !Options {
    var o: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len < 2 or arg[0] != '-') {
            o.thing = arg;
            o.args = args[i + 1 ..];
            break;
        }
        if (is(arg, "--yes")) o.yes = true else if (is(arg, "--ask")) o.ask = true else if (is(arg, "--full")) o.full = true else if (is(arg, "--live") or is(arg, "--every")) {
            // As if the table had been named.
            o.thing = "table";
            o.args = args[i..];
            break;
        } else {
            const names = [_]struct { []const u8, ?grants.Interface }{ .{ "--grant", null }, .{ "--dir", .files }, .{ "--camera", .camera }, .{ "--net", .net }, .{ "--program", .program }, .{ "--file", .content } };
            const of = for (names) |n| {
                if (is(arg, n[0])) break n[1];
            } else if (is(arg, "--offered-by")) null else return complain("there is no option {s}. Options for a table or an app come after it, and - is the standard input. See vp --help", .{arg});
            i += 1;
            if (i == args.len) return complain("{s} needs something after it", .{arg});
            if (is(arg, "--offered-by")) {
                o.offered = std.fmt.parseInt(c.pid_t, args[i], 10) catch return complain("--offered-by is only for the terminal", .{});
                continue;
            }
            var given: Options.Given = .{ .of = of, .what = args[i] };
            if (of == null) {
                const at = std.mem.indexOfScalar(u8, args[i], '=') orelse return complain("--grant needs NAME=WHAT", .{});
                given.want = args[i][0..at];
                given.what = args[i][at + 1 ..];
            }
            try o.given.append(a, given);
        }
    }
    if (o.yes and o.ask) return complain("--yes and --ask cannot both be", .{});
    return o;
}

/// Something is meant to be read. A window that was started by a desktop has
/// neither a terminal nor anything to read.
fn piped() bool {
    const kind = kindOf(0) orelse return false;
    return kind == c.S.IFREG or kind == c.S.IFIFO;
}

fn kindOf(fd: c.fd_t) ?u32 {
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var s: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &s)) != .SUCCESS) return null;
        return s.mode & c.S.IFMT;
    }
    var s: c.Stat = undefined;
    return if (c.fstat(fd, &s) == 0) s.mode & c.S.IFMT else null;
}

fn input(a: Allocator, _: std.Io) !Got {
    return .{ .name = "", .bytes = child.readRest(a, 0, 512 << 20, null) catch |err| return complain("it cannot be read: {t}", .{err}) };
}

pub fn get(a: Allocator, io: std.Io, name: []const u8) !Got {
    if (std.mem.indexOf(u8, name, "://") == null) {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, name, a, .limited(512 << 20)) catch |err| return switch (err) {
            error.FileNotFound => complain("there is no app or file \"{s}\". For a program in a terminal: vp terminal {s}", .{ name, name }),
            error.IsDir => complain("{s} is a folder", .{name}),
            else => complain("{s} cannot be read: {t}", .{ name, err }),
        };
        return .{ .name = name, .bytes = bytes };
    }
    const from = net.server(a, name) catch return complain("this is not an address: {s}", .{name});
    const got = net.fetch(a, .server, from, .{ .url = name }, "", null) catch |err| return switch (err) {
        error.Denied => if (std.ascii.startsWithIgnoreCase(name, "http:")) complain("addresses have to begin with https, not http", .{}) else complain("{s} is on this computer or network", .{from}),
        error.NoHost => complain("there is no server {s}", .{from}),
        error.TooLarge => complain("it is larger than {d} MB", .{net.MOST >> 20}),
        error.NoProgram => complain("this needs curl", .{}),
        else => complain("{s} does not answer as it should", .{from}),
    };
    if (got.location.len > 0) return complain("it is now at {s}", .{try package.clean(a, got.location, 500)});
    if (got.status != 200) return complain("{s} answered with {d}", .{ from, got.status });
    return .{ .name = name, .from = from, .bytes = got.data };
}

/// An app. The first of its arguments is the file that it shows, if it says
/// that it shows files.
fn module(a: Allocator, io: std.Io, o: *const Options, app: Got, all: []const []const u8, conn: ?vp.transport.Conn) !Outcome {
    if (!std.mem.startsWith(u8, app.bytes, "\x00asm")) return complain("{s} is not a WebAssembly module", .{app.name});
    var content: ?Content = null;
    var rest = o.args;
    // What a program elsewhere wrote after it names nothing here.
    if (o.offered == null and rest.len > 0 and rest[0].len > 0 and rest[0][0] != '-') {
        const about = package.aboutOf(a, app.bytes) catch null orelse null;
        const shows = if (about) |x| for (x.wants) |*want| {
            if (grants.interfaceOf(want) == .content) break true;
        } else false else false;
        if (shows) {
            const got = try get(a, io, rest[0]);
            content = try holds(a, got, kinds.of(got.name, got.bytes));
            rest = rest[1..];
        }
    }
    return start(a, io, o, app, rest, content, all, conn);
}

fn holds(a: Allocator, got: Got, kind: []const u8) !Content {
    if (got.from.len > 0 or got.name.len == 0) return .of(if (got.name.len > 0) try package.clean(a, std.fs.path.basename(std.mem.sliceTo(got.name, '?')), 200) else "", kind, got.bytes);
    return .file(try a.dupeZ(u8, got.name), kind);
}

fn start(a: Allocator, io: std.Io, o: *const Options, app: Got, args: []const []const u8, content: ?Content, all: []const []const u8, given: ?vp.transport.Conn) !Outcome {
    if (!small) {
        if (given orelse (vp.connected.connect() catch null)) |own| {
            var conn = own;
            defer conn.close();
            return .{ .code = try @import("run.zig").run(a, io, o, .{ .app = app, .args = args, .content = if (content) |*k| k else null }, &conn) };
        }
        if (o.offered != null) return complain("the terminal is gone", .{});
    }
    if (!marks.supported()) {
        // What was read once cannot be read again there.
        if (content != null and content.?.name.len == 0) {
            if (@import("builtin").os.tag != .linux) return complain("first save it in a file", .{});
            return .{ .window = try a.dupe([]const u8, &.{try std.fmt.allocPrint(a, "/proc/{d}/fd/{d}", .{ c.getpid(), content.?.fd })}) };
        }
        return .{ .window = all };
    }
    // The terminal is ours, but on another computer.
    if (content != null) return complain("over SSH, only the file can be shown and not the app: vp {s}", .{content.?.name});
    var program: ?[]const u8 = null;
    for (o.given.items) |g| if (g.of == .program) {
        program = g.what;
    } else return complain("what the app gets is decided where the terminal is. Only --program is for here", .{});
    return .{ .code = try @import("offer.zig").run(app.bytes, args, program) };
}

/// Anything that is no app.
fn show(a: Allocator, io: std.Io, o: *const Options, got: Got, all: []const []const u8, conn: ?vp.transport.Conn) !Outcome {
    const kind = kinds.of(got.name, got.bytes);
    var apps: Apps = try .load(a, io);
    const chosen = apps.chosen(kind);
    if (chosen == null or is(chosen.?, "table")) {
        if (kinds.isData(kind) or chosen != null) return .{ .code = try table.run(a, io, o.args, .{ .bytes = got.bytes, .name = if (got.name.len > 0) got.name else null }) };
    }
    if (!o.full and conn == null and marks.supported()) {
        if (got.bytes.len > marks.LONGEST) return complain("it is too large to show among the lines. Try vp --full {s}", .{got.name});
        if (!std.mem.startsWith(u8, kind, "text/") or chosen != null) {
            var buffer: [64 << 10]u8 = undefined;
            var out = std.Io.File.stdout().writerStreaming(io, &buffer);
            const name = std.fs.path.basename(got.name);
            try marks.write(&out.interface, .{ .kind = kind, .name = name, .bytes = got.bytes }, try std.fmt.allocPrint(a, "{s}: this terminal has no app that shows {s}\r\n", .{ if (name.len > 0) name else "vp", kind }));
            try out.interface.flush();
            return .{ .code = 0 };
        }
    }
    // Whoever reads this wants no window, and it must not take the place of
    // what runs in this terminal.
    if (!o.full and conn == null and c.isatty(1) == 0 and c.getenv("VIEWPORT") != null and !std.mem.startsWith(u8, kind, "text/")) {
        const size = if (kinds.size(got.bytes)) |x| try std.fmt.allocPrint(a, ", {d} by {d}", .{ x[0], x[1] }) else "";
        try std.Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "{s}{s}{s}{s}, {d} bytes\n", .{ got.name, if (got.name.len > 0) ": " else "", kind, size, got.bytes.len }));
        return .{ .code = 0 };
    }
    const place = (if (small) null else try apps.forKind(kind)) orelse {
        // Text is best as it is.
        if (std.mem.startsWith(u8, kind, "text/")) {
            try std.Io.File.stdout().writeStreamingAll(io, got.bytes);
            return .{ .code = 0 };
        }
        if (small) return .{ .window = all };
        return complain("there is no app for {s}. {s} can name one: open = {s} NAME", .{ kind, apps.file, kind });
    };
    return start(a, io, o, try get(a, io, place), o.args, try holds(a, got, kind), all, conn);
}

test "options before the thing, and arguments after it" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = try parse(a, &.{ "--dir", "/tmp", "--yes", "notes", "--yes", "--dir" });
    try t.expect(o.yes and o.given.items.len == 1 and o.given.items[0].of == .files);
    try t.expectEqualStrings("notes", o.thing.?);
    try t.expectEqual(2, o.args.len);
    const live = try parse(a, &.{ "--every", "2", "ls" });
    try t.expectEqualStrings("table", live.thing.?);
    try t.expectEqual(3, live.args.len);
    try t.expect((try parse(a, &.{})).thing == null);
    try t.expectEqualStrings("-", (try parse(a, &.{"-"})).thing.?);
}
