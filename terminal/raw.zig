//! Pictures that a program prints as they are, as `cat photo.png` does. No text
//! begins with these bytes. The terminal of a program puts a carriage return
//! before each line feed, which can be undone, and both formats say themselves
//! where they end.
const std = @import("std");

/// Larger ones are left alone.
const MOST = 32 << 20;
/// Of one that never ends, this much is printed after all.
const SPILL = 4096;

pub const Raw = struct {
    gpa: std.mem.Allocator,
    held: std.ArrayList(u8) = .empty,
    state: enum { none, start, png, jpeg } = .none,
    /// Line feeds have a carriage return before them.
    twice: bool = true,
    /// One that may belong to a line feed.
    waiting: bool = false,
    /// Where the next part begins.
    next: usize = 0,
    /// The last part is the last one.
    last: bool = false,
    scan: bool = false,

    const PNG = "\x89PNG\r\n\x1a\n";
    const PNG_TWICE = "\x89PNG\r\r\n\x1a\r\n";
    const JPEG = "\xff\xd8\xff";

    pub fn deinit(r: *Raw) void {
        r.held.deinit(r.gpa);
    }

    pub fn holds(r: *const Raw) bool {
        return r.state != .none;
    }

    /// `to` has `text`, and `picture`, which says whether it took it.
    pub fn feed(r: *Raw, bytes: []const u8, to: anytype) !void {
        var i: usize = 0;
        while (i < bytes.len) {
            if (r.state == .none) {
                const at = first(bytes, i);
                // In the middle of a letter, it is part of that one.
                if (at < bytes.len and inside(bytes[0..at])) {
                    try to.text(bytes[i .. at + 1]);
                    i = at + 1;
                    continue;
                }
                if (at > i) try to.text(bytes[i..at]);
                i = at;
                if (at == bytes.len) return;
                r.state = .start;
            }
            if (r.state == .start) {
                try r.held.append(r.gpa, bytes[i]);
                i += 1;
                const h = r.held.items;
                if (std.mem.eql(u8, h, PNG) or std.mem.eql(u8, h, PNG_TWICE)) {
                    r.twice = h.len == PNG_TWICE.len;
                    r.state = .png;
                    r.held.clearRetainingCapacity();
                    try r.held.appendSlice(r.gpa, PNG);
                    r.next = PNG.len;
                } else if (std.mem.eql(u8, h, JPEG)) {
                    r.twice = true;
                    r.state = .jpeg;
                    r.next = 2;
                } else if (!std.mem.startsWith(u8, PNG, h) and !std.mem.startsWith(u8, PNG_TWICE, h) and !std.mem.startsWith(u8, JPEG, h)) {
                    // The last byte can begin another one.
                    const again = h.len > 1;
                    const own = r.held.items[0 .. h.len - @intFromBool(again)];
                    try to.text(own);
                    if (again) i -= 1;
                    r.reset();
                }
                continue;
            }
            const b = bytes[i];
            i += 1;
            if (r.waiting) {
                r.waiting = false;
                if (b != '\n') try r.held.append(r.gpa, '\r');
            }
            if (b == '\r' and r.twice) r.waiting = true else try r.held.append(r.gpa, b);
            const over = if (r.state == .png) r.png() else r.jpeg();
            if (over) {
                if (!try to.picture(if (r.state == .png) "image/png" else "image/jpeg", r.held.items)) try r.spill(to);
                r.reset();
            } else if (r.held.items.len > MOST) try r.release(to);
        }
    }

    /// Where 0x89 or 0xff is. This sees everything that programs print.
    fn first(bytes: []const u8, from: usize) usize {
        const V = @Vector(32, u8);
        var i = from;
        while (i + 32 <= bytes.len) : (i += 32) {
            const v: V = bytes[i..][0..32].*;
            const hit = (v == @as(V, @splat(0x89))) | (v == @as(V, @splat(0xff)));
            if (@reduce(.Or, hit)) return i + @ctz(@as(u32, @bitCast(hit)));
        }
        while (i < bytes.len) : (i += 1) if (bytes[i] == 0x89 or bytes[i] == 0xff) return i;
        return i;
    }

    fn inside(before: []const u8) bool {
        var n: usize = 1;
        while (n <= 3 and n <= before.len) : (n += 1) {
            const b = before[before.len - n];
            if (b & 0xc0 == 0x80) continue;
            return (std.unicode.utf8ByteSequenceLength(b) catch 1) > n;
        }
        return false;
    }

    /// It stopped in the middle. What is shown then is what other terminals
    /// show, but not all of it.
    pub fn release(r: *Raw, to: anytype) !void {
        if (r.state == .none) return;
        try r.spill(to);
        r.reset();
    }

    fn spill(r: *Raw, to: anytype) !void {
        const h = r.held.items;
        // The end, which may have a prompt in it.
        for (h[h.len -| SPILL..]) |b| {
            if (b == '\n') try to.text("\r");
            try to.text(&.{b});
        }
    }

    fn reset(r: *Raw) void {
        const gpa = r.gpa;
        if (r.held.capacity > 1 << 20) r.held.clearAndFree(gpa) else r.held.clearRetainingCapacity();
        r.* = .{ .gpa = gpa, .held = r.held };
    }

    fn png(r: *Raw) bool {
        const h = r.held.items;
        while (true) {
            if (r.last) return h.len >= r.next;
            if (h.len < r.next + 8) return false;
            const size = std.mem.readInt(u32, h[r.next..][0..4], .big);
            r.last = std.mem.eql(u8, h[r.next + 4 ..][0..4], "IEND");
            r.next += 12 + @as(usize, size);
        }
    }

    fn jpeg(r: *Raw) bool {
        const h = r.held.items;
        while (true) {
            if (r.scan) {
                // Until a marker that is no part of it.
                while (r.next + 1 < h.len) : (r.next += 1) {
                    if (h[r.next] != 0xff) continue;
                    const m = h[r.next + 1];
                    if (m == 0 or m == 0xff or (m >= 0xd0 and m <= 0xd7)) continue;
                    r.scan = false;
                    break;
                } else return false;
            }
            if (h.len < r.next + 2) return false;
            const m = h[r.next + 1];
            if (h[r.next] == 0xff and m == 0xd9) return true;
            if (h.len < r.next + 4) return false;
            // Damaged, so what follows says nothing.
            if (h[r.next] != 0xff) {
                r.scan = true;
                continue;
            }
            if (m == 0xff) {
                r.next += 1;
                continue;
            }
            r.next += 2 + @as(usize, std.mem.readInt(u16, h[r.next + 2 ..][0..2], .big));
            r.scan = m == 0xda;
        }
    }
};

test "pictures among other output" {
    const t = std.testing;
    const Log = struct {
        out: std.ArrayList(u8) = .empty,
        yes: bool = true,
        pub fn text(l: *@This(), s: []const u8) !void {
            try l.out.appendSlice(t.allocator, s);
        }
        pub fn picture(l: *@This(), kind: []const u8, bytes: []const u8) !bool {
            if (l.yes) try l.out.print(t.allocator, "<{s} {d} {x}>", .{ kind, bytes.len, std.hash.Crc32.hash(bytes) });
            return l.yes;
        }
    };
    const png = Raw.PNG ++ "\x00\x00\x00\x03abcd\r\n\x89zzzz" ++ "\x00\x00\x00\x00IEND1234";
    const jpeg = "\xff\xd8\xff\xe0\x00\x06\xff\xd9\n\r\xff\xda\x00\x03x1\xff\x002\xff\xd13\n\xff\xd9";
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(t.allocator);
    try input.appendSlice(t.allocator, "é\xc3\x89 Ä\xc3\x84\xff");
    for ([_][]const u8{ png, jpeg }) |p| for (p) |b| {
        if (b == '\n') try input.append(t.allocator, '\r');
        try input.append(t.allocator, b);
    };
    try input.appendSlice(t.allocator, "$ \x89P");
    var wanted: std.ArrayList(u8) = .empty;
    defer wanted.deinit(t.allocator);
    try wanted.print(t.allocator, "é\xc3\x89 Ä\xc3\x84\xff<image/png {d} {x}><image/jpeg {d} {x}>$ ", .{ png.len, std.hash.Crc32.hash(png), jpeg.len, std.hash.Crc32.hash(jpeg) });
    for ([_]usize{ 1, 2, 3, 7, 4096 }) |step| {
        var log: Log = .{};
        defer log.out.deinit(t.allocator);
        var r: Raw = .{ .gpa = t.allocator };
        defer r.deinit();
        var i: usize = 0;
        while (i < input.items.len) : (i += step) try r.feed(input.items[i..@min(input.items.len, i + step)], &log);
        try t.expectEqualStrings(wanted.items, log.out.items);
        try t.expect(r.holds());
        try r.release(&log);
        try t.expect(std.mem.endsWith(u8, log.out.items, "$ \x89P"));
    }
}
