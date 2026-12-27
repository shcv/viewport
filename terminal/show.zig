//! `vp show`: shows a table, or a tree of JSON, from a file or another
//! program. In a terminal that takes data it sends them, and text otherwise.
//! It needs nothing of the window, so it can also be a small program of its
//! own, for other computers.
const std = @import("std");
const vp = @import("viewport");
const marks = vp.marks;
const data = vp.data;
const c = std.c;
const Allocator = std.mem.Allocator;

/// More than this is slow to send, so only the first rows are.
const MOST = 4 << 20;
/// What can be read.
const LONGEST = 512 << 20;

const HELP =
    \\vp show [FILE] - show a table or a tree from JSON, CSV or an Isoform snapshot
    \\
    \\  docker ps --format json | vp show
    \\                               without a file, it reads what another program prints
    \\  --type json|csv|tsv|isoform  if it guesses wrong
    \\  --size A,B                   write these columns as sizes: 48.2 kB
    \\  --percent A,B                or as percent
    \\  --bar A,B                    or with a bar beside the number
    \\  --hide A,B                   leave these out
    \\  --sort A                     sort by it, or by -A from the largest
    \\  --name NAME                  what it is called
    \\  --text                       text, also where data can be shown
    \\  --snapshot                   write an Isoform snapshot, with types and all of the above
    \\
;

const Options = struct {
    file: ?[]const u8 = null,
    format: ?data.Format = null,
    name: ?[]const u8 = null,
    sort: ?[]const u8 = null,
    hints: std.ArrayList(struct { show: ?data.Show, names: []const u8 }) = .empty,
    as: enum { best, text, snapshot } = .best,
};

/// Returns what the program ends with.
pub fn run(gpa: Allocator, io: std.Io, args: []const []const u8) !u8 {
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
        } else if (std.mem.startsWith(u8, arg, "--")) {
            const kinds = .{ .{ "--size", data.Show.size }, .{ "--percent", data.Show.percent }, .{ "--bar", data.Show.bar }, .{ "--hide", null } };
            i += 1;
            if (i == args.len) return complain("{s} needs a value. See vp show --help", .{arg});
            const value = args[i];
            inline for (kinds) |k| {
                if (is(arg, k[0])) {
                    try o.hints.append(a, .{ .show = k[1], .names = value });
                    break;
                }
            } else if (is(arg, "--type")) {
                o.format = std.meta.stringToEnum(data.Format, value) orelse return complain("There is no type \"{s}\"", .{value});
            } else if (is(arg, "--name")) {
                o.name = value;
            } else if (is(arg, "--sort")) {
                o.sort = value;
            } else return complain("There is no option {s}. See vp show --help", .{arg});
        } else if (o.file == null) {
            o.file = if (is(arg, "-")) null else arg;
        } else return complain("Only one file at a time", .{});
    }
    if (o.file == null and c.isatty(0) != 0) {
        std.debug.print("{s}", .{HELP});
        return 2;
    }

    const file = if (o.file) |path| std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| return complain("{s}: {t}", .{ path, err }) else std.Io.File.stdin();
    defer if (o.file != null) file.close(io);
    var buffer: [64 << 10]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    const bytes = reader.interface.allocRemaining(a, .limited(LONGEST)) catch |err| return complain("cannot read it: {t}", .{err});
    const format = o.format orelse data.guess(o.file, bytes) orelse return complain("This is neither JSON nor CSV. If it is, say so with --type", .{});
    var d = data.read(gpa, format, bytes) catch |err| return complain("this is no {t} that can be shown: {t}", .{ format, err });
    defer d.deinit();

    // Whether what was sent is all that there is to say.
    var plain = true;
    for (o.hints.items) |h| {
        var names = std.mem.tokenizeScalar(u8, h.names, ',');
        while (names.next()) |name| {
            const f = &d.fields[d.field(name) orelse return complain("There is no column \"{s}\"", .{name})];
            if (h.show) |s| f.show = s else f.hidden = true;
            plain = false;
        }
    }
    if (o.sort) |by| {
        // A name can begin with "-" too.
        const down = d.field(by) == null and std.mem.startsWith(u8, by, "-");
        d.sort = .{ .field = d.field(if (down) by[1..] else by) orelse return complain("There is no column \"{s}\"", .{by}), .down = down };
        plain = false;
    }

    var out_buffer: [64 << 10]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    const w = &out.interface;
    const sent = switch (o.as) {
        .text => false,
        .snapshot => {
            const all = data.snapshot(a, &d) catch |err| return complain("it has no rows: {t}", .{err});
            try w.writeAll(all);
            try w.flush();
            return 0;
        },
        .best => marks.supported() and try send(a, w, &d, format, bytes, plain, o.name orelse if (o.file) |f| std.fs.path.basename(f) else ""),
    };
    if (!sent) {
        if (d.sort) |s| {
            // Text is sorted before it is written.
            const order = try data.order(a, &d, s, "");
            const rows = try a.alloc([]const data.Value, d.rows.len);
            for (rows, order) |*to, from| to.* = d.rows[from];
            d.rows = rows;
        }
        data.write(gpa, w, &d, .{ .width = width() orelse std.math.maxInt(usize) }) catch |err| return stopped(&out, err);
    }
    w.flush() catch |err| return stopped(&out, err);
    return 0;
}

/// Whoever reads this may have seen enough, such as `head`.
fn stopped(out: *const std.Io.File.Writer, err: anyerror) !u8 {
    if (out.err) |why| if (why == error.BrokenPipe) return 0;
    return err;
}

fn complain(comptime format: []const u8, args: anytype) u8 {
    std.debug.print("vp show: " ++ format ++ "\n", args);
    return 1;
}

/// Returns whether it was possible.
fn send(a: Allocator, w: *std.Io.Writer, d: *data.Data, format: data.Format, bytes: []const u8, plain: bool, name: []const u8) !bool {
    if (d.tree) |v| if (!v.branch()) return false;
    var show: marks.Show = .{ .format = format, .name = name, .bytes = bytes };
    if (!plain or bytes.len > MOST) {
        if (d.tree != null) return false;
        const all = d.rows;
        defer d.rows = all;
        // Sorted, so that the first are the ones that matter.
        if (bytes.len > MOST) if (d.sort) |s| {
            const order = try data.order(a, d, s, "");
            const rows = try a.alloc([]const data.Value, all.len);
            for (rows, order) |*to, from| to.* = all[from];
            d.rows = rows;
        };
        show.format = .isoform;
        show.bytes = try data.snapshot(a, d);
        while (show.bytes.len > MOST) {
            // A little less than fits if all rows were alike.
            const keep = d.rows.len * (MOST / 1024) / (show.bytes.len / 1024 + 1) * 9 / 10;
            if (keep == 0) return false;
            d.rows = d.rows[0..keep];
            show.bytes = try data.snapshot(a, d);
        }
        show.more = all.len - d.rows.len;
    }
    const spare = try std.fmt.allocPrint(a, "{d} rows that this terminal cannot show. Try again with --text.\r\n", .{d.rows.len});
    try marks.write(w, show, spare);
    return true;
}

fn width() ?usize {
    var size: std.posix.winsize = undefined;
    if (c.ioctl(1, c.T.IOCGWINSZ, &size) != 0 or size.col == 0) return null;
    return size.col;
}
