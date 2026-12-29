//! `vp table`, and `vp` for files that are data: shows a table, or a tree of JSON, from a file or another
//! program. In a terminal that takes data it sends them, and text otherwise.
//! It needs nothing of the window, so it can also be a small program of its
//! own, for other computers.
const std = @import("std");
const vp = @import("viewport");
const marks = vp.marks;
const data = vp.data;
const diff = @import("diff.zig");
const c = std.c;
const Allocator = std.mem.Allocator;

/// More than this is slow to send, so only the first rows are.
const MOST = 4 << 20;
/// What can be read.
const LONGEST = 512 << 20;

const HELP =
    \\vp FILE [OPTIONS] or vp table [OPTIONS] [FILE]
    \\                             - show a table or a tree from JSON, CSV or an Isoform snapshot, or a diff
    \\
    \\  docker ps --format json | vp
    \\                               without a file, it reads what another program prints
    \\  docker ps --format json | vp table --sort Names
    \\  git diff | vp                files, line numbers and changes
    \\  tail -f log.jsonl | vp --live
    \\                               show rows as they come, one on each line
    \\  vp --every 2 docker ps --format json
    \\                               run a command every 2 seconds and show what it prints
    \\                               now. All other options come before the command
    \\
    \\What to show:
    \\  --type json|csv|tsv|isoform|diff
    \\                               if it guesses wrong
    \\  --at PATH                    only this part of a tree: services.0.ports
    \\  --columns A,B                only these columns
    \\  --hide A,B                   all but these
    \\  --filter WORDS               only rows that have all of these words
    \\  --sort A                     sort by it, or by -A from the largest
    \\  --rows 1:20                  only these rows, after all of the above
    \\
    \\How to write numbers:
    \\  --size A,B                   as sizes: 48.2 kB
    \\  --percent A,B                as percent
    \\  --bar A,B                    with a bar beside them
    \\  --time A,B                   as times, if they count seconds or finer since 1970
    \\  --plain A,B                  as they are
    \\
    \\How to print it, instead of what is best for where it goes:
    \\  --text                       columns of text
    \\  --brief                      few words, for agents: some rows as CSV and a summary of the rest
    \\  --snapshot                   an Isoform snapshot, with types and all of the above
    \\  --name NAME                  what it is called
    \\
;

/// Asks for few words. It names the output that it means, as DEVICE:INODE, so
/// that what goes into another file or program stays whole.
const BRIEF = "VIEWPORT_BRIEF";

const Hint = struct { show: ?data.Show = null, only: bool = false, names: []const u8 };

const Options = struct {
    file: ?[]const u8 = null,
    format: ?data.Format = null,
    diff: ?bool = null,
    name: ?[]const u8 = null,
    at: ?[]const u8 = null,
    sort: ?[]const u8 = null,
    filter: []const u8 = "",
    rows: ?[2]usize = null,
    hints: std.ArrayList(Hint) = .empty,
    as: enum { best, text, brief, snapshot } = .best,
    live: bool = false,
    every: ?f64 = null,
    command: []const []const u8 = &.{},
};

pub const Given = struct { bytes: []const u8, name: ?[]const u8 };

/// Returns what the program ends with.
/// `given` is what to show, if it was read before.
pub fn run(gpa: Allocator, io: std.Io, args: []const []const u8, given: ?Given) !u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var o: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const is = struct {
            fn is(x: []const u8, y: []const u8) bool {
                return std.mem.eql(u8, x, y);
            }
        }.is;
        if (is(arg, "--help") or is(arg, "-h")) {
            try std.Io.File.stdout().writeStreamingAll(io, HELP);
            return 0;
        } else if (is(arg, "--text")) {
            o.as = .text;
        } else if (is(arg, "--snapshot")) {
            o.as = .snapshot;
        } else if (is(arg, "--brief")) {
            o.as = .brief;
        } else if (is(arg, "--live")) {
            o.live = true;
        } else if (o.every != null and (is(arg, "--") or !std.mem.startsWith(u8, arg, "--"))) {
            // All that is left, with its own options.
            o.command = args[if (is(arg, "--")) i + 1 else i..];
            break;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            const kinds = .{ .{ "--size", data.Show.size }, .{ "--percent", data.Show.percent }, .{ "--bar", data.Show.bar }, .{ "--time", data.Show.time }, .{ "--plain", data.Show.plain }, .{ "--hide", null } };
            i += 1;
            if (i == args.len) return complain("{s} needs a value. See vp table --help", .{arg});
            const value = args[i];
            inline for (kinds) |k| {
                if (is(arg, k[0])) {
                    try o.hints.append(a, .{ .show = k[1], .names = value });
                    break;
                }
            } else if (is(arg, "--type")) {
                o.diff = is(value, "diff");
                if (!o.diff.?) o.format = std.meta.stringToEnum(data.Format, value) orelse return complain("There is no type \"{s}\"", .{value});
            } else if (is(arg, "--name")) {
                o.name = value;
            } else if (is(arg, "--sort")) {
                o.sort = value;
            } else if (is(arg, "--columns")) {
                try o.hints.append(a, .{ .only = true, .names = value });
            } else if (is(arg, "--filter")) {
                o.filter = value;
            } else if (is(arg, "--at")) {
                o.at = value;
            } else if (is(arg, "--rows")) {
                o.rows = rowsOf(value) orelse return complain("--rows needs two numbers, such as 1:20", .{});
            } else if (is(arg, "--every")) {
                const seconds = std.fmt.parseFloat(f64, value) catch 0;
                if (!(seconds >= 0.1 and seconds <= 86400)) return complain("--every needs a number of seconds, from 0.1", .{});
                o.every = seconds;
            } else return complain("There is no option {s}. See vp table --help", .{arg});
        } else if (given == null and o.file == null) {
            o.file = if (is(arg, "-")) null else arg;
        } else return complain("Only one file at a time", .{});
    }
    if (given) |g| {
        if (o.live or o.every != null) return complain("--live and --every read it themselves: vp table --live FILE", .{});
        o.file = g.name;
    }
    if (o.every != null and o.command.len == 0) return complain("--every needs a command after the options", .{});
    if (o.live and (o.at != null or o.sort != null or o.rows != null or o.as != .best)) return complain("--live shows all rows in the order that they come", .{});
    var out_buffer: [64 << 10]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    if (o.every != null) return again(gpa, io, &o, &out) catch |err| stopped(&out, err);
    if (given == null and o.file == null and c.isatty(0) != 0) {
        std.debug.print("{s}", .{HELP});
        return 2;
    }
    const file = if (given != null) null else if (o.file) |path| std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| return complain("{s}: {t}", .{ path, err }) else std.Io.File.stdin();
    defer if (o.file != null) if (file) |f| f.close(io);
    if (o.live) return follow(gpa, file.?.handle, &o, &out) catch |err| stopped(&out, err);
    var buffer: [64 << 10]u8 = undefined;
    const bytes = if (given) |g| g.bytes else bytes: {
        var reader = file.?.readerStreaming(io, &buffer);
        break :bytes reader.interface.allocRemaining(a, .limited(LONGEST)) catch |err| return complain("cannot read it: {t}", .{err});
    };
    var said: []const u8 = "";
    var got = (try load(gpa, a, &o, bytes, &said)) orelse {
        // What another program printed must not get lost.
        if (o.file == null) {
            out.interface.writeAll(bytes) catch |err| return stopped(&out, err);
            out.interface.flush() catch |err| return stopped(&out, err);
        }
        return complain("{s}", .{said});
    };
    defer got.data.deinit();
    print(gpa, a, &out.interface, &got, &o) catch |err| return stopped(&out, err);
    out.interface.flush() catch |err| return stopped(&out, err);
    return 0;
}

/// "3:9", ":9", "3:" or "3", counted from one. As the first and how many.
fn rowsOf(s: []const u8) ?[2]usize {
    const cut = std.mem.indexOfScalar(u8, s, ':');
    const from = if (cut == 0) 1 else std.fmt.parseInt(usize, s[0 .. cut orelse s.len], 10) catch return null;
    const end = if (cut) |at| (if (at + 1 == s.len) std.math.maxInt(usize) else std.fmt.parseInt(usize, s[at + 1 ..], 10) catch return null) else from;
    return if (from == 0 or end < from) null else .{ from - 1, end - from + 1 };
}

const Got = struct {
    data: data.Data,
    name: []const u8 = "",
    /// What was read, if that is all that there is to say.
    raw: ?struct { format: data.Format, bytes: []const u8 } = null,
    /// A diff, which is text already.
    text: ?[]const u8 = null,
};

/// Read it, and do what the options say. Without a result, `said` has why.
fn load(gpa: Allocator, a: Allocator, o: *const Options, bytes: []const u8, said: *[]const u8) !?Got {
    var got: Got = undefined;
    if (o.diff orelse (o.format == null and diff.is(bytes))) {
        const d = diff.read(gpa, bytes) catch |err| {
            said.* = try std.fmt.allocPrint(a, "this is no diff that can be shown: {t}", .{err});
            return null;
        };
        got = .{ .data = d.data, .name = d.name, .text = bytes };
    } else {
        const format = o.format orelse data.guess(o.file, bytes) orelse {
            said.* = "This is neither JSON nor CSV. If it is, say so with --type";
            return null;
        };
        got = .{ .data = data.read(gpa, format, bytes) catch |err| {
            said.* = try std.fmt.allocPrint(a, "this is no {t} that can be shown: {t}", .{ format, err });
            return null;
        }, .raw = .{ .format = format, .bytes = bytes } };
    }
    errdefer got.data.deinit();
    if (o.name) |n| got.name = n else if (o.file) |f| if (got.name.len == 0) {
        got.name = std.fs.path.basename(f);
    };
    const d = &got.data;
    if (try arrange(a, o, d, false)) |why| {
        said.* = why;
        d.deinit();
        return null;
    }
    if (o.at != null or o.sort != null or o.rows != null or o.hints.items.len > 0 or o.filter.len > 0) {
        got.raw = null;
        got.text = null;
    }
    return got;
}

/// Returns why it was not possible. Rows that come later may lack columns.
fn arrange(a: Allocator, o: *const Options, d: *data.Data, later: bool) !?[]const u8 {
    if (o.at) |path| {
        var v = d.tree orelse try data.together(d);
        var parts = std.mem.tokenizeScalar(u8, path, '.');
        while (parts.next()) |part| v = switch (v) {
            .record => |all| for (all) |pair| {
                if (std.mem.eql(u8, pair.name, part)) break pair.value;
            } else null,
            .list => |all| if (std.fmt.parseInt(usize, part, 10)) |i| (if (i < all.len) all[i] else null) else |_| null,
            else => null,
        } orelse return try std.fmt.allocPrint(a, "There is no \"{s}\" at {s}", .{ part, path });
        try data.arrange(d, v);
    }
    const none = "There is no column \"{s}\"";
    for (o.hints.items) |h| {
        if (h.only) for (d.fields) |*f| {
            f.hidden = true;
        };
        var names = std.mem.tokenizeScalar(u8, h.names, ',');
        while (names.next()) |name| {
            const f = &d.fields[d.field(name) orelse if (later) continue else return try std.fmt.allocPrint(a, none, .{name})];
            if (h.only) f.hidden = false else if (h.show) |s| f.show = s else f.hidden = true;
        }
    }
    if (o.sort) |by| {
        // A name can begin with "-" too.
        const down = d.field(by) == null and std.mem.startsWith(u8, by, "-");
        d.sort = .{ .field = d.field(if (down) by[1..] else by) orelse return try std.fmt.allocPrint(a, none, .{by}), .down = down };
    }
    if (o.filter.len > 0 or o.rows != null) {
        if (d.tree != null) return "--filter and --rows are for tables, and this is a tree. --at shows a part of it";
        const which = try data.order(a, d, d.sort, o.filter);
        try pick(d, if (o.rows) |r| which[@min(r[0], which.len)..@min(which.len, r[0] +| r[1])] else which);
    }
    return null;
}

/// Keep only these rows, in this order.
fn pick(d: *data.Data, which: []const u32) !void {
    const rows = try d.arena.allocator().alloc([]const data.Value, which.len);
    for (rows, which) |*to, from| to.* = d.rows[from];
    d.rows = rows;
    d.measure();
}

fn wantsBrief() bool {
    const named = c.getenv(BRIEF) orelse return false;
    var buffer: [64]u8 = undefined;
    const own = identity(&buffer) orelse return false;
    return std.mem.eql(u8, std.mem.span(named), own);
}

/// The same as `stat -Lc %d:%i /dev/stdout`.
fn identity(buffer: []u8) ?[]const u8 {
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var s: linux.Statx = undefined;
        if (linux.errno(linux.statx(1, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &s)) != .SUCCESS) return null;
        // As the C library puts the two parts together.
        const major: u64 = s.dev_major;
        const minor: u64 = s.dev_minor;
        const dev = (major & 0xfffff000) << 32 | (major & 0xfff) << 8 | (minor & 0xffffff00) << 12 | (minor & 0xff);
        return std.fmt.bufPrint(buffer, "{d}:{d}", .{ dev, s.ino }) catch null;
    }
    var s: c.Stat = undefined;
    if (c.fstat(1, &s) != 0) return null;
    return std.fmt.bufPrint(buffer, "{d}:{d}", .{ s.dev, s.ino }) catch null;
}

fn print(gpa: Allocator, a: Allocator, w: *std.Io.Writer, got: *Got, o: *const Options) !void {
    const d = &got.data;
    const as = if (o.as == .best and wantsBrief()) .brief else o.as;
    switch (as) {
        .snapshot => return w.writeAll(data.snapshot(a, d) catch |err| {
            std.debug.print("vp table: a snapshot needs rows: {t}\n", .{err});
            return;
        }),
        .best => if (marks.supported()) if (try pack(a, got, "", 0)) |show| {
            const spare = try std.fmt.allocPrint(a, "{d} rows that this terminal cannot show. Try again with --text.\r\n", .{d.rows.len});
            return marks.write(w, show, spare);
        },
        else => {},
    }
    // What was a diff stays one.
    if (got.text) |text| return w.writeAll(text);
    // Text is sorted before it is written.
    const which = try data.order(a, d, d.sort, "");
    if (as == .brief) return data.brief(gpa, w, d, which, if (o.rows != null) .{ .rows = std.math.maxInt(usize) } else .{});
    if (d.tree == null) try pick(d, which);
    // In a file it can be read anywhere, so there it is in UTC.
    if (c.isatty(1) != 0) d.zone = vp.local_time.zone;
    try data.write(gpa, w, d, .{ .width = width() orelse std.math.maxInt(usize) });
}

/// Run the command again and again.
fn again(gpa: Allocator, io: std.Io, o: *const Options, out: *std.Io.File.Writer) !u8 {
    const w = &out.interface;
    const live = marks.supported();
    var id: [16]u8 = undefined;
    newId(io, &id);
    var shown = false;
    var last: []u8 = &.{};
    defer gpa.free(last);
    while (true) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const ran = std.process.run(gpa, io, .{ .argv = o.command, .stdout_limit = .limited(LONGEST), .stderr_limit = .limited(1 << 20) }) catch |err| return complain("{s}: {t}", .{ o.command[0], err });
        defer gpa.free(ran.stderr);
        const same = std.mem.eql(u8, ran.stdout, last);
        gpa.free(last);
        last = ran.stdout;
        if (!same or !shown) {
            var said: []const u8 = "";
            if (try load(gpa, a, o, ran.stdout, &said)) |v| {
                var got = v;
                defer got.data.deinit();
                if (got.name.len == 0) got.name = o.command[0];
                if (live) {
                    const show = (try pack(a, &got, &id, 14)) orelse return complain("this cannot be shown", .{});
                    if (shown) try marks.change(w, .set, show) else try marks.write(w, show, "This terminal cannot show it. Try again with --text.\r\n");
                } else {
                    if (shown) try w.writeByte('\n');
                    try print(gpa, a, w, &got, o);
                }
                shown = true;
                try w.flush();
            } else if (!shown) {
                // What the command itself says is better than what is wrong with it here.
                if (ran.stderr.len > 0) std.debug.print("{s}", .{ran.stderr});
                return complain("{s}", .{said});
            }
        }
        try std.Io.sleep(io, .fromMilliseconds(@intFromFloat(o.every.? * 1000)), .awake);
    }
}

fn newId(io: std.Io, to: *[16]u8) void {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    to.* = std.fmt.bytesToHex(bytes, .lower);
}

/// Show lines as they come, together with others that come in the same moment.
fn follow(gpa: Allocator, fd: c_int, o: *const Options, out: *std.Io.File.Writer) !u8 {
    const w = &out.interface;
    const live = marks.supported();
    var id: [16]u8 = undefined;
    newId(out.io, &id);
    var held: std.ArrayList(u8) = .empty;
    defer held.deinit(gpa);
    var head: ?[]u8 = null;
    defer if (head) |x| gpa.free(x);
    var format = o.format;
    var shown = false;
    var over = false;
    while (!over) {
        // Wait for the first line, and then only a moment for more.
        var first: ?i64 = null;
        while (held.items.len < MOST) {
            var poll = [_]c.pollfd{.{ .fd = fd, .events = c.POLL.IN, .revents = 0 }};
            const left: c_int = if (first) |at| @intCast(std.math.clamp(at + 100 - now(), 0, 100)) else -1;
            if (first != null and left == 0) break;
            const ready = c.poll(&poll, 1, left);
            if (ready < 0) return complain("cannot wait for input", .{});
            if (ready == 0) break;
            try held.ensureUnusedCapacity(gpa, 64 << 10);
            const free = held.unusedCapacitySlice();
            const n = c.read(fd, free.ptr, free.len);
            if (n < 0) return complain("cannot read it", .{});
            if (n == 0) {
                over = true;
                break;
            }
            held.items.len += @intCast(n);
            if (first == null and std.mem.indexOfScalar(u8, held.items, '\n') != null) first = now();
        }
        const end = if (over) held.items.len else if (std.mem.lastIndexOfScalar(u8, held.items, '\n')) |at| at + 1 else {
            if (held.items.len >= MOST) return complain("a line is too long", .{});
            continue;
        };
        if (end == 0) continue;
        const lines = held.items[0..end];
        defer held.replaceRangeAssumeCapacity(0, end, &.{});
        if (!live) {
            // They stay as they are for whoever reads them.
            try w.writeAll(lines);
            try w.flush();
            continue;
        }
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        if (format == null) {
            const guessed = data.guess(o.file, lines);
            format = if (guessed == .csv or guessed == .tsv) guessed else .json;
        }
        var batch: std.Io.Writer.Allocating = .init(a);
        if (format == .json) try objects(a, &batch.writer, lines) else {
            if (head) |x| try batch.writer.writeAll(x) else {
                const at = if (std.mem.indexOfScalar(u8, lines, '\n')) |x| x + 1 else lines.len;
                head = try gpa.dupe(u8, lines[0..at]);
            }
            try batch.writer.writeAll(lines);
        }
        var d = data.read(gpa, format.?, batch.written()) catch |err| return complain("this cannot be shown: {t}", .{err});
        defer d.deinit();
        _ = try arrange(a, o, &d, true);
        if (d.rows.len == 0) continue;
        const show: marks.Show = .{ .format = .isoform, .name = o.name orelse "", .live = &id, .lines = 14, .bytes = try data.snapshot(a, &d) };
        if (shown) try marks.change(w, .add, show) else try marks.write(w, show, "This terminal cannot show it.\r\n");
        shown = true;
        try w.flush();
    }
    return 0;
}

fn now() i64 {
    var at: c.timespec = undefined;
    _ = c.clock_gettime(.MONOTONIC, &at);
    return at.sec * 1000 + @divFloor(at.nsec, 1000_000);
}

/// A list of these lines. One that is no JSON record is a record with text, so
/// that nothing is lost.
fn objects(a: Allocator, w: *std.Io.Writer, lines: []const u8) !void {
    try w.writeByte('[');
    var comma = false;
    var each = std.mem.tokenizeAny(u8, lines, "\r\n");
    while (each.next()) |line| {
        const s = std.mem.trim(u8, line, " \t");
        if (s.len == 0) continue;
        if (comma) try w.writeByte(',');
        comma = true;
        if (s[0] == '{' and try std.json.validate(a, s) and std.unicode.utf8ValidateSlice(s)) {
            try w.writeAll(s);
        } else {
            try w.writeAll("{\"text\":");
            try std.json.Stringify.encodeJsonString(if (std.unicode.utf8ValidateSlice(s)) s else try std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(s)}), .{}, w);
            try w.writeByte('}');
        }
    }
    try w.writeByte(']');
}

/// Whoever reads this may have seen enough, such as `head`.
fn stopped(out: *const std.Io.File.Writer, err: anyerror) !u8 {
    if (out.err) |why| if (why == error.BrokenPipe) return 0;
    return err;
}

fn complain(comptime format: []const u8, args: anytype) u8 {
    std.debug.print("vp table: " ++ format ++ "\n", args);
    return 1;
}

/// What to send for it, if it can be shown.
fn pack(a: Allocator, got: *Got, live: []const u8, lines: u16) !?marks.Show {
    const d = &got.data;
    if (d.tree) |v| if (!v.branch()) return null;
    var show: marks.Show = .{ .format = .json, .name = got.name, .live = live, .lines = lines, .bytes = "" };
    if (got.raw) |raw| if (raw.bytes.len <= MOST) {
        show.format = raw.format;
        show.bytes = raw.bytes;
        return show;
    };
    if (d.tree) |v| {
        var out: std.Io.Writer.Allocating = .init(a);
        try data.writeJson(&out.writer, v);
        show.bytes = out.written();
        return if (show.bytes.len <= MOST) show else null;
    }
    show.format = .isoform;
    show.bytes = try data.snapshot(a, d);
    if (show.bytes.len <= MOST) return show;
    const all = d.rows;
    defer d.rows = all;
    // Sorted, so that the first are the ones that matter.
    if (d.sort) |s| {
        const order = try data.order(a, d, s, "");
        const rows = try a.alloc([]const data.Value, all.len);
        for (rows, order) |*to, from| to.* = all[from];
        d.rows = rows;
    }
    while (show.bytes.len > MOST) {
        // A little less than fits if all rows were alike.
        const keep = d.rows.len * (MOST / 1024) / (show.bytes.len / 1024 + 1) * 9 / 10;
        if (keep == 0) return null;
        d.rows = d.rows[0..keep];
        show.bytes = try data.snapshot(a, d);
    }
    show.more = all.len - d.rows.len;
    return show;
}

fn width() ?usize {
    var size: std.posix.winsize = undefined;
    if (c.ioctl(1, c.T.IOCGWINSZ, &size) != 0 or size.col == 0) return null;
    return size.col;
}

test "which rows" {
    const t = std.testing;
    try t.expectEqual([2]usize{ 2, 7 }, rowsOf("3:9").?);
    try t.expectEqual([2]usize{ 0, 9 }, rowsOf(":9").?);
    try t.expectEqual([2]usize{ 2, 1 }, rowsOf("3").?);
    try t.expectEqual(2, rowsOf("3:").?[0]);
    for ([_][]const u8{ "0:3", "9:3", "x", "" }) |s| try t.expectEqual(null, rowsOf(s));
}

test "lines that are not all records" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try objects(arena.allocator(), &out.writer, "{\"a\":1}\r\n\n{oh\"\n");
    try std.testing.expectEqualStrings("[{\"a\":1},{\"text\":\"{oh\\\"\"}]", out.written());
}
