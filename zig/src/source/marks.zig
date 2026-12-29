//! What programs can say to this terminal besides text, and the program's side
//! of it. Each mark is an escape sequence (an APC) that others ignore:
//!
//!     ESC _ vp;show;KEY=VALUE;...;BASE64 ESC \    data to show here
//!     TEXT                                        for when that fails
//!     ESC _ vp;end ESC \
//!     ESC _ vp;ask ESC \                          answered with ESC _ vp;1 ESC \
//!
//! Data can change after they were shown. `show` then has `live=ID`, with an ID
//! that nobody else has, and two marks without other text go on with it:
//!
//!     ESC _ vp;add;live=ID;type=...;BASE64 ESC \     more rows below
//!     ESC _ vp;set;live=ID;type=...;BASE64 ESC \     all of it is new
//!
//! The keys are `type` (json, csv, tsv or isoform, or for other files a media
//! type such as image/png), `name`, and `more`, how
//! many rows there are that were not sent, and `lines`, for how many to leave
//! room if there may be more later. A terminal skips keys that it does
//! not know.
//!
//! A program can also offer an app that runs here (`offer.zig`):
//!
//!     ESC _ vp;app;OP;KEY=VALUE;...;BASE64 ESC \
//!
//! A program sends them only to a terminal that takes them. That is so if
//! `VIEWPORT_TTY` names the terminal it writes to. A program in tmux, or in
//! another terminal that was started from this one, inherits the variable but
//! has another terminal. Over SSH, where it is not set, the program asks.
const std = @import("std");
const data = @import("../core/data.zig");
const Allocator = std.mem.Allocator;

pub const START = "\x1b_vp;";
pub const STOP = "\x1b\\";
pub const VARIABLE = "VIEWPORT_TTY";

/// The most that one mark can have.
const MOST = 24 << 20;
/// The longest data in one of them.
pub const LONGEST = (MOST - 4096) / 4 * 3;
/// The most text for when it fails.
const SPARE = 4096;

pub const Mark = union(enum) {
    text: []const u8,
    ask,
    show: Show,
    add: Show,
    set: Show,
    app: App,
};

/// A step of offering an app. All but the first have the key that the terminal
/// answered it with, so ordinary output that looks like this does nothing.
pub const App = struct {
    op: Op,
    /// Of an offer, made up by the program.
    id: []const u8 = "",
    key: []const u8 = "",
    /// Of the package: BLAKE3 in hexadecimal, and how long it is.
    hash: []const u8 = "",
    size: u64 = 0,
    bytes: []const u8 = "",

    /// `part` has some of the package and `start` comes after the last one.
    /// `say` is for the app, `beat` says that the program still runs, and `end`
    /// that it is done.
    pub const Op = enum { offer, part, start, say, beat, end };
};

/// Data that this knows, or else a file of another `kind`.
pub const Show = struct { format: ?data.Format = null, kind: []const u8 = "", name: []const u8 = "", more: u64 = 0, live: []const u8 = "", lines: u16 = 0, bytes: []const u8 };

/// Finds marks in what a program prints. `to` has two functions: `print` for
/// the text, and `mark`, which says whether it could do something with it.
pub const Finder = struct {
    gpa: Allocator,
    /// The start of what may be a mark.
    held: std.ArrayList(u8) = .empty,
    in: bool = false,
    /// Too long. What is left of it is dropped.
    over: bool = false,
    /// The text for when it fails, if it did not.
    spare: ?std.ArrayList(u8) = null,

    pub fn deinit(f: *Finder) void {
        f.held.deinit(f.gpa);
        if (f.spare) |*s| s.deinit(f.gpa);
    }

    pub fn feed(f: *Finder, bytes: []const u8, to: anytype) !void {
        var i: usize = 0;
        while (i < bytes.len) {
            if (!f.in and f.held.items.len == 0) {
                const at = std.mem.indexOfScalarPos(u8, bytes, i, 0x1b) orelse bytes.len;
                if (at > i) try f.print(bytes[i..at], to);
                if (at == bytes.len) return;
                try f.held.append(f.gpa, 0x1b);
                i = at + 1;
                continue;
            }
            const b = bytes[i];
            if (!f.in) {
                if (b != START[f.held.items.len]) {
                    // Something else. This byte can begin another one.
                    try f.release(to);
                    continue;
                }
                try f.held.append(f.gpa, b);
                i += 1;
                f.in = f.held.items.len == START.len;
                continue;
            }
            // Nearly all of it is plain, so take as much as there is.
            var end = i;
            while (end < bytes.len and bytes[end] >= 0x20 and bytes[end] < 0x7f) end += 1;
            if (end > i and f.held.getLast() != 0x1b) {
                if (f.held.items.len + end - i > MOST) f.over = true;
                if (!f.over) try f.held.appendSlice(f.gpa, bytes[i..end]);
                i = end;
                continue;
            }
            if (f.held.getLast() == 0x1b) {
                if (b == '\\') {
                    i += 1;
                    f.held.items.len -= 1;
                    f.in = false;
                    defer f.over = false;
                    defer if (f.held.capacity > 1 << 16) f.held.clearAndFree(f.gpa) else f.held.clearRetainingCapacity();
                    if (!f.over) try f.done(f.held.items[START.len..], to);
                    continue;
                }
                // It broke off, and this is the next sequence.
                f.drop();
                try f.held.append(f.gpa, 0x1b);
                continue;
            }
            if (b == 0x1b) {
                try f.held.append(f.gpa, b);
                i += 1;
            } else f.drop();
        }
    }

    fn drop(f: *Finder) void {
        f.held.clearRetainingCapacity();
        f.in = false;
        f.over = false;
    }

    fn release(f: *Finder, to: anytype) !void {
        var own: [START.len]u8 = undefined;
        const n = f.held.items.len;
        @memcpy(own[0..n], f.held.items);
        f.held.clearRetainingCapacity();
        try f.print(own[0..n], to);
    }

    fn print(f: *Finder, text: []const u8, to: anytype) !void {
        const s = if (f.spare) |*s| s else return to.print(text);
        try s.appendSlice(f.gpa, text);
        // The end is missing if the program was stopped. A prompt tells.
        if (s.items.len > SPARE or std.mem.indexOf(u8, s.items, "\x1b]133;") != null) try f.bring(to);
    }

    fn bring(f: *Finder, to: anytype) !void {
        var s = f.spare orelse return;
        f.spare = null;
        defer s.deinit(f.gpa);
        try to.print(s.items);
    }

    fn done(f: *Finder, body: []const u8, to: anytype) !void {
        if (std.mem.eql(u8, body, "end")) {
            if (f.spare) |*s| s.deinit(f.gpa);
            f.spare = null;
            return;
        }
        const what = body[0 .. std.mem.indexOfScalar(u8, body, ';') orelse body.len];
        // One that did not end.
        if (!std.mem.eql(u8, what, "add") and !std.mem.eql(u8, what, "set")) try f.bring(to);
        if (std.mem.eql(u8, body, "ask")) {
            _ = try to.mark(.ask);
            return;
        }
        const last = std.mem.lastIndexOfScalar(u8, body, ';') orelse return;
        if (std.mem.eql(u8, what, "app")) return f.doneApp(body[0..last], body[last + 1 ..], to);
        var show: Show = .{ .format = .json, .bytes = "" };
        var parts = std.mem.splitScalar(u8, body[0..last], ';');
        const kind = std.meta.stringToEnum(enum { show, add, set }, parts.first()) orelse return;
        while (parts.next()) |part| {
            const cut = std.mem.indexOfScalar(u8, part, '=') orelse continue;
            const v = part[cut + 1 ..];
            if (std.mem.eql(u8, part[0..cut], "type")) {
                show.format = std.meta.stringToEnum(data.Format, v);
                if (show.format == null and (v.len > 100 or std.mem.indexOfScalar(u8, v, '/') == null)) return;
                show.kind = if (show.format == null) v else "";
            }
            if (std.mem.eql(u8, part[0..cut], "name")) show.name = v;
            if (std.mem.eql(u8, part[0..cut], "live") and v.len <= 32) show.live = v;
            if (std.mem.eql(u8, part[0..cut], "lines")) show.lines = std.fmt.parseInt(u16, v, 10) catch 0;
            if (std.mem.eql(u8, part[0..cut], "more")) show.more = std.fmt.parseInt(u32, v, 10) catch 0;
        }
        const decoder = std.base64.standard.Decoder;
        const text = body[last + 1 ..];
        const bytes = try f.gpa.alloc(u8, decoder.calcSizeForSlice(text) catch return);
        defer f.gpa.free(bytes);
        decoder.decode(bytes, text) catch return;
        show.bytes = bytes;
        switch (kind) {
            .show => if (try to.mark(.{ .show = show })) {
                f.spare = .empty;
            },
            .add => _ = try to.mark(.{ .add = show }),
            .set => _ = try to.mark(.{ .set = show }),
        }
    }

    fn doneApp(f: *Finder, head: []const u8, text: []const u8, to: anytype) !void {
        var parts = std.mem.splitScalar(u8, head, ';');
        _ = parts.first();
        var m: App = .{ .op = std.meta.stringToEnum(App.Op, parts.next() orelse return) orelse return };
        while (parts.next()) |part| {
            const cut = std.mem.indexOfScalar(u8, part, '=') orelse continue;
            const v = part[cut + 1 ..];
            if (v.len > 64) return;
            for (v) |b| if (!std.ascii.isAlphanumeric(b)) return;
            inline for (.{ "id", "key", "hash" }) |name| if (std.mem.eql(u8, part[0..cut], name)) {
                @field(m, name) = v;
            };
            if (std.mem.eql(u8, part[0..cut], "size")) m.size = std.fmt.parseInt(u64, v, 10) catch return;
        }
        const decoder = std.base64.standard.Decoder;
        const bytes = try f.gpa.alloc(u8, decoder.calcSizeForSlice(text) catch return);
        defer f.gpa.free(bytes);
        decoder.decode(bytes, text) catch return;
        m.bytes = bytes;
        _ = try to.mark(.{ .app = m });
    }
};

/// Print a step of offering an app.
pub fn writeApp(w: *std.Io.Writer, m: App) !void {
    try w.print(START ++ "app;{t}", .{m.op});
    inline for (.{ "id", "key", "hash" }) |name| if (@field(m, name).len > 0) try w.print(";" ++ name ++ "={s}", .{@field(m, name)});
    if (m.size > 0) try w.print(";size={d}", .{m.size});
    try w.writeByte(';');
    try std.base64.standard.Encoder.encodeWriter(w, m.bytes);
    try w.writeAll(STOP);
}

/// Print a mark that shows this, and the text for when that fails.
pub fn write(w: *std.Io.Writer, s: Show, spare: []const u8) !void {
    try mark(w, "show", s);
    try w.writeAll(spare);
    try w.writeAll(START ++ "end" ++ STOP);
}

/// Change what was shown with the same `live`.
pub fn change(w: *std.Io.Writer, how: enum { add, set }, s: Show) !void {
    try mark(w, @tagName(how), s);
}

fn mark(w: *std.Io.Writer, what: []const u8, s: Show) !void {
    try w.print(START ++ "{s};type={s}", .{ what, if (s.format) |f| @tagName(f) else s.kind });
    if (s.live.len > 0) try w.print(";live={s}", .{s.live});
    if (s.lines > 0) try w.print(";lines={d}", .{s.lines});
    if (s.name.len > 0) {
        try w.writeAll(";name=");
        for (s.name) |b| try w.writeByte(if (b < 0x20 or b >= 0x7f or b == ';') '_' else b);
    }
    if (s.more > 0) try w.print(";more={d}", .{s.more});
    try w.writeByte(';');
    try std.base64.standard.Encoder.encodeWriter(w, s.bytes);
    try w.writeAll(STOP);
}

// ── The program's side ────────────────────────────────────────────────

const c = std.c;

extern "c" fn ttyname_r(fd: c_int, buffer: [*]u8, len: usize) c_int;

/// The terminal that this prints to takes data.
pub fn supported() bool {
    if (c.isatty(1) == 0) return false;
    if (c.getenv(VARIABLE)) |named| {
        var own: [128]u8 = undefined;
        if (ttyname_r(1, &own, own.len) != 0) return false;
        return std.mem.eql(u8, std.mem.span(named), std.mem.sliceTo(&own, 0));
    }
    // Only where it can be true, since a question takes time.
    if (c.getenv("SSH_CONNECTION") == null or c.getenv("TMUX") != null) return false;
    return ask() orelse false;
}

/// Ask the terminal itself. The second question is one that all of them
/// answer, so the wait is short where the first means nothing.
fn ask() ?bool {
    const fd = c.open("/dev/tty", .{ .ACCMODE = .RDWR, .NOCTTY = true });
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var before: c.termios = undefined;
    if (c.tcgetattr(fd, &before) != 0) return null;
    var raw = before;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.cc[@intFromEnum(c.V.MIN)] = 0;
    raw.cc[@intFromEnum(c.V.TIME)] = 0;
    if (c.tcsetattr(fd, .DRAIN, &raw) != 0) return null;
    defer _ = c.tcsetattr(fd, .DRAIN, &before);
    const question = START ++ "ask" ++ STOP ++ "\x1b[c";
    if (c.write(fd, question, question.len) != question.len) return null;
    var got: [256]u8 = undefined;
    var n: usize = 0;
    while (n < got.len) {
        var poll = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
        if (c.poll(&poll, 1, 1500) <= 0) return null;
        const more = c.read(fd, got[n..].ptr, got.len - n);
        if (more <= 0) return null;
        n += @intCast(more);
        const answer = std.mem.indexOf(u8, got[0..n], "\x1b[?") orelse continue;
        if (std.mem.indexOfScalarPos(u8, got[0..n], answer, 'c') == null) continue;
        return std.mem.indexOf(u8, got[0..answer], START ++ "1") != null;
    }
    return null;
}

// ── Tests ─────────────────────────────────────────────────────────────

const t = std.testing;

const Log = struct {
    out: std.ArrayList(u8) = .empty,
    yes: bool = true,

    pub fn print(l: *Log, text: []const u8) !void {
        try l.out.appendSlice(t.allocator, text);
    }

    pub fn mark(l: *Log, m: Mark) !bool {
        switch (m) {
            .show => |s| try l.out.print(t.allocator, "<{s} {s} {d} {s}>", .{ if (s.format) |f| @tagName(f) else s.kind, s.name, s.more, s.bytes }),
            .add, .set => |s| try l.out.print(t.allocator, "<{t} {s} {s}>", .{ m, s.live, s.bytes }),
            .app => |a| try l.out.print(t.allocator, "<{t} {s}{s} {s} {d} {s}>", .{ a.op, a.id, a.key, a.hash, a.size, a.bytes }),
            else => try l.out.print(t.allocator, "<{t}>", .{m}),
        }
        return l.yes;
    }
};

fn expectFound(input: []const u8, yes: bool, wanted: []const u8) !void {
    // However the bytes arrive.
    for ([_]usize{ 1, 2, 3, 7, 4096 }) |step| {
        var log: Log = .{ .yes = yes };
        defer log.out.deinit(t.allocator);
        var f: Finder = .{ .gpa = t.allocator };
        defer f.deinit();
        var i: usize = 0;
        while (i < input.len) : (i += step) try f.feed(input[i..@min(input.len, i + step)], &log);
        try t.expectEqualStrings(wanted, log.out.items);
    }
}

test "marks among other output" {
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("a\x1b[31mb\x1b_Gx\x1b\\");
    try write(w, .{ .format = .csv, .name = "a;\x1bb.csv", .more = 3, .bytes = "x,y\n1,2" }, "a table");
    try w.writeAll("after\x1b\x1b_vp;ask\x1b\\!");
    try expectFound(out.written(), true, "a\x1b[31mb\x1b_Gx\x1b\\<csv a__b.csv 3 x,y\n1,2>after\x1b<ask>!");
    try expectFound(out.written(), false, "a\x1b[31mb\x1b_Gx\x1b\\<csv a__b.csv 3 x,y\n1,2>a tableafter\x1b<ask>!");
    out.clearRetainingCapacity();
    try write(w, .{ .kind = "image/png", .name = "a.png", .bytes = "\x89PNG" }, "a picture");
    try expectFound(out.written(), true, "<image/png a.png 0 \x89PNG>");
}

test "marks that change what was shown" {
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try change(&out.writer, .add, .{ .format = .json, .live = "a1", .bytes = "[1]" });
    try out.writer.writeAll("text");
    try change(&out.writer, .set, .{ .format = .json, .live = "a1", .bytes = "[2]" });
    try expectFound(out.written(), true, "<add a1 [1]>text<set a1 [2]>");
}

test "marks that offer an app" {
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try writeApp(&out.writer, .{ .op = .offer, .id = "a1", .hash = "00ff", .size = 5 });
    try out.writer.writeAll("text");
    try writeApp(&out.writer, .{ .op = .part, .key = "b2", .bytes = "\x00asm" });
    try writeApp(&out.writer, .{ .op = .beat, .key = "b2" });
    try expectFound(out.written(), true, "<offer a1 00ff 5 >text<part b2  0 \x00asm><beat b2  0 >");
    try expectFound("\x1b_vp;app;dance;\x1b\\\x1b_vp;app;offer;id=a b;\x1b\\\x1b_vp;app;say;key=b;!\x1b\\.", true, ".");
}

test "marks that are damaged or do not end" {
    // Stopped in the middle, and the shell goes on.
    try expectFound("\x1b_vp;show;type=json;AAAA\r\n\x1b[1m$ ", true, "\r\n\x1b[1m$ ");
    try expectFound("\x1b_vp;show;type=json;AAAA\x1b[1m$ ", true, "\x1b[1m$ ");
    try expectFound("\x1b_vp;show;type=json;!!\x1b\\text\x1b_vp;end\x1b\\", true, "text");
    try expectFound("\x1b_vp;show;type=new;AAAA\x1b\\text\x1b_vp;end\x1b\\", true, "text");
    try expectFound("\x1b_vp;show;type=json;MQ==\x1b\\text\x1b]133;A\x07$ ", true, "<json  0 1>text\x1b]133;A\x07$ ");
    try expectFound("\x1b_vp;later;x=1;\x1b\\text", true, "text");
}
