//! Data that programs showed, among the lines of a screen. Each takes as many
//! lines as its view needs and has plain text in them, which is what is copied,
//! searched, and left when the data is gone. The lines are links to an address
//! that only this screen knows. So they are found again wherever they went, and
//! what a program clears or writes over is no longer part of it.
const std = @import("std");
const vp = @import("viewport");
const screens = @import("screen.zig");
const marks = @import("viewport").marks;
const Screen = screens.Screen;
const data = vp.data;
const present = vp.present;
const Allocator = std.mem.Allocator;

/// All data together, as it was sent. The oldest go first.
const MOST = 64 << 20;
const MANY = 200;
/// The most lines one takes.
const TALLEST = 18;
/// The most rows of one that grows, and the most that was sent for them.
const LONGEST = 50_000;
const LARGEST = 16 << 20;

pub const Result = struct {
    id: u32,
    name: []const u8,
    more: u64,
    /// What its program calls it to change it.
    live: []const u8,
    data: data.Live,
    view: present.State,
    /// Of each line, in cells.
    widths: []u16,
    size: usize,

    pub fn options(r: *const Result, line: f32) present.Options {
        return .{ .name = r.name, .missing = r.more, .row_height = @round(line * 1.4), .height = line * @as(f32, @floatFromInt(r.widths.len)) - 4, .follow = r.live.len > 0 };
    }

    fn free(r: *Result, gpa: Allocator) void {
        r.view.deinit();
        r.data.deinit();
        gpa.free(r.name);
        gpa.free(r.live);
        gpa.free(r.widths);
        gpa.destroy(r);
    }
};

/// Where one is, in rows from the top of the screen.
pub const Seen = struct { result: *Result, top: i32, rows: u16, first: u16, end: u16 };

pub const Results = struct {
    gpa: Allocator,
    /// Nobody else can make links to these.
    secret: [16]u8 = @splat('0'),
    all: std.ArrayList(*Result) = .empty,
    next: u32 = 1,

    pub fn deinit(r: *Results) void {
        for (r.all.items) |each| each.free(r.gpa);
        r.all.deinit(r.gpa);
    }

    /// Whether this address is one of these lines.
    pub fn owns(r: *const Results, address: []const u8) bool {
        return r.all.items.len > 0 and std.mem.startsWith(u8, address, "x-result:") and std.mem.startsWith(u8, address[9..], &r.secret);
    }

    /// Put it where the cursor is. `line` is the height of a line.
    pub fn add(r: *Results, s: *Screen, show: marks.Show, line: f32) !bool {
        // An editor has the screen to itself, and draws over everything.
        if (s.alone() or s.cols < 20) return false;
        const gpa = r.gpa;
        var d = data.read(gpa, show.format, show.bytes) catch |err| return if (err == error.OutOfMemory) err else false;
        d.zone = vp.local_time.zone;
        if (d.tree) |v| if (!v.branch()) {
            // A single value is best as text.
            d.deinit();
            return false;
        };
        var live = data.Live.init(gpa, d) catch |err| {
            d.deinit();
            return err;
        };
        errdefer live.deinit();
        var view: present.State = .init(gpa);
        errdefer view.deinit();
        const wanted = present.height(&live.all, &view, .{ .row_height = @round(line * 1.4), .height = 10_000, .missing = show.more });
        const most = std.math.clamp(@as(usize, s.rowCount()) -| 3, 4, TALLEST);
        const lines: usize = @intFromFloat(std.math.clamp(@max(@ceil((wanted + 4) / line), @as(f32, @floatFromInt(show.lines))), 2, @as(f32, @floatFromInt(most))));

        var text: std.Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        try data.write(gpa, &text.writer, &live.all, .{ .width = s.cols - 1, .lines = lines });
        const widths = try gpa.alloc(u16, lines);
        errdefer gpa.free(widths);
        const name = try gpa.dupe(u8, show.name);
        errdefer gpa.free(name);
        const called = try gpa.dupe(u8, show.live);
        errdefer gpa.free(called);
        const own = try gpa.create(Result);
        errdefer gpa.destroy(own);
        try r.all.ensureUnusedCapacity(gpa, 1);

        const id = r.next;
        r.next +%= 1;
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const w = &out.writer;
        if (s.column() > 0) try w.writeAll("\r\n");
        // Without the program's colors.
        try w.writeAll("\x1b[m");
        var parts = std.mem.splitScalar(u8, text.written(), '\n');
        for (widths, 0..) |*width, i| {
            const part = parts.next() orelse "";
            // An empty line has nothing that could be a link.
            const content = if (part.len > 0) part else " ";
            width.* = @intCast(@min(s.cols, data.cells(content)));
            try w.print("\x1b]8;;x-result:{s}/{d}/{d}\x1b\\{s}\x1b]8;;\x1b\\\r\n", .{ r.secret, id, i, content });
        }
        s.write(out.written());

        own.* = .{ .id = id, .name = name, .more = show.more, .live = called, .data = live, .view = view, .widths = widths, .size = show.bytes.len };
        r.all.appendAssumeCapacity(own);
        r.trim();
        return true;
    }

    fn trim(r: *Results) void {
        var total: usize = 0;
        for (r.all.items) |each| total += each.size;
        while (r.all.items.len > 1 and (total > MOST or r.all.items.len > MANY)) {
            const old = r.all.orderedRemove(0);
            total -= old.size;
            old.free(r.gpa);
        }
    }

    /// More rows for one that is here, or all of it again.
    pub fn change(r: *Results, show: marks.Show, add_: bool) !bool {
        if (show.live.len == 0) return false;
        const own = for (r.all.items) |each| {
            if (std.mem.eql(u8, each.live, show.live)) break each;
        } else return false;
        const gpa = r.gpa;
        var d = data.read(gpa, show.format, show.bytes) catch |err| return if (err == error.OutOfMemory) err else false;
        d.zone = vp.local_time.zone;
        if (add_) {
            // Fewer if each of them is large.
            const each = (own.size + show.bytes.len) / (own.data.all.rows.len + d.rows.len + 1) + 1;
            const gone = own.data.add(d, @min(LONGEST, LARGEST / each)) catch |err| return if (err == error.OutOfMemory) err else false;
            own.view.moved(gone);
            own.size = each * own.data.all.rows.len;
        } else {
            var live = data.Live.init(gpa, d) catch |err| {
                d.deinit();
                return err;
            };
            errdefer live.deinit();
            try own.view.replaced(&own.data.all, &live.all);
            std.mem.swap(data.Live, &own.data, &live);
            live.deinit();
            own.size = show.bytes.len;
            own.more = show.more;
            if (gpa.dupe(u8, show.name)) |name| {
                gpa.free(own.name);
                own.name = name;
            } else |_| {}
        }
        r.trim();
        return true;
    }

    /// Those in sight, from the top.
    pub fn seen(r: *const Results, s: *Screen, a: Allocator) ![]Seen {
        var out: std.ArrayList(Seen) = .empty;
        if (r.all.items.len == 0 or s.alone()) return out.items;
        for (s.rows.items, 0..) |*row, i| {
            if (!row.linked) continue;
            const y: u16 = @intCast(i);
            const address = try s.linkAt(a, 0, y);
            if (!r.owns(address)) continue;
            var parts = std.mem.splitScalar(u8, address[9 + r.secret.len + 1 ..], '/');
            const id = std.fmt.parseInt(u32, parts.first(), 10) catch continue;
            const at = std.fmt.parseInt(u16, parts.next() orelse continue, 10) catch continue;
            const result = for (r.all.items) |each| {
                if (each.id == id) break each;
            } else continue;
            if (at >= result.widths.len) continue;
            const last = if (out.items.len > 0) &out.items[out.items.len - 1] else null;
            if (last != null and last.?.result == result and last.?.end == y) {
                last.?.end += 1;
                continue;
            }
            // A narrower window breaks its lines.
            var above: i32 = 0;
            var rows: u16 = 0;
            for (result.widths, 0..) |width, k| {
                const takes = @max(1, std.math.divCeil(u16, width, s.cols) catch 1);
                if (k < at) above += takes;
                rows += takes;
            }
            try out.append(a, .{ .result = result, .top = @as(i32, y) - above, .rows = rows, .first = y, .end = y + 1 });
        }
        return out.items;
    }
};
