//! Offers an app to the terminal that this program runs in, also over SSH. The
//! app is a module (specs/modules.md) and runs beside the user, who decides what
//! it may have there. This program stays here, and the two send each other
//! messages. Nothing but the terminal is needed for that:
//!
//!     program    ESC _ vp;app;offer;id=ID;hash=HASH;size=N; ESC \
//!     terminal   ESC _ vp;for;ID;KEY;send ESC \       or "have", or "no"
//!     program    ESC _ vp;app;part;key=KEY;BASE64 ESC \     unless it has it
//!     program    ESC _ vp;app;start;key=KEY; ESC \
//!     program    ESC _ vp;app;say;key=KEY;BASE64 ESC \
//!     terminal   ESC _ vp;to;KEY;BASE64 ESC \
//!     program    ESC _ vp;app;beat;key=KEY; ESC \           every two seconds
//!     both       ESC _ vp;app;end;key=KEY; ESC \   and   ESC _ vp;over;KEY ESC \
//!
//! What `say` and `to` carry is one stream each way, of messages with their
//! length before them (4 bytes, little-endian).
const std = @import("std");
const marks = @import("marks.zig");
const c = std.c;
const Allocator = std.mem.Allocator;

/// How often the program says that it is there.
pub const BEAT = 2000;
/// Of one message.
pub const MOST = 16 << 20;
/// Of the stream or the package, in one mark.
const PART = 36 << 10;
/// How long a terminal may take for its first answer.
const PATIENCE = 5000;

/// Whether this terminal takes data at all. Cheap, except over SSH.
pub const supported = marks.supported;

/// Offer a packed module. It gets `args` when it asks for them. Null if this terminal does not take it, so that the
/// program has to do without.
pub fn offer(gpa: Allocator, package: []const u8, args: []const []const u8) !?*Channel {
    if (!supported()) return null;
    const fd = c.open("/dev/tty", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true });
    if (fd < 0) return null;
    errdefer _ = c.close(fd);
    const ch = try gpa.create(Channel);
    errdefer gpa.destroy(ch);
    ch.* = .{ .gpa = gpa, .fd = fd };
    errdefer ch.in.deinit(gpa);
    if (c.pipe(&ch.stop) != 0) return error.System;
    errdefer for (ch.stop) |p| {
        _ = c.close(p);
    };
    try tame(fd);
    errdefer untame();
    var hash: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(package, &hash, .{});
    const id = try random();
    try ch.mark(.{ .op = .offer, .id = &id, .hash = &std.fmt.bytesToHex(hash, .lower), .size = package.len });
    const answer: ?bool = while (true) {
        if (!try ch.ready(PATIENCE)) break null;
        const m = (try ch.next()) orelse break null;
        if (m != .answer or !std.mem.eql(u8, m.answer.id, &id)) continue;
        if (m.answer.key.len != ch.key.len) break null;
        @memcpy(&ch.key, m.answer.key);
        break m.answer.has;
    };
    const has = answer orelse {
        untame();
        for (ch.stop) |p| _ = c.close(p);
        _ = c.close(fd);
        ch.in.deinit(gpa);
        gpa.destroy(ch);
        return null;
    };
    if (!has) {
        var left = package;
        while (left.len > 0) {
            const n = @min(left.len, PART);
            try ch.mark(.{ .op = .part, .key = &ch.key, .bytes = left[0..n] });
            left = left[n..];
        }
    }
    last_len = (try std.fmt.bufPrint(&last_words, marks.START ++ "app;end;key={s};" ++ marks.STOP, .{&ch.key})).len;
    const joined = try std.mem.join(gpa, "\x00", args);
    defer gpa.free(joined);
    if (joined.len > PART) return error.TooLarge;
    try ch.mark(.{ .op = .start, .key = &ch.key, .bytes = joined });
    ch.thread = try .spawn(.{}, Channel.beats, .{ch});
    return ch;
}

const Said = union(enum) {
    answer: struct { id: []const u8, key: []const u8, has: bool },
    to: struct { key: []const u8, text: []const u8 },
    over: []const u8,
};

pub const Channel = struct {
    gpa: Allocator,
    fd: c.fd_t,
    key: [32]u8 = undefined,
    /// Of what is written: a mark must not have another one in it.
    mutex: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,
    stop: [2]c.fd_t = undefined,
    thread: ?std.Thread = null,
    /// What came from the terminal, and how much of it is done with.
    in: std.ArrayList(u8) = .empty,
    used: usize = 0,
    /// Of the stream, and how much of it was handed out.
    got: std.ArrayList(u8) = .empty,
    taken: usize = 0,
    over: bool = false,

    /// Ends the app too, if it still runs.
    pub fn close(ch: *Channel) void {
        _ = c.write(ch.stop[1], "x", 1);
        if (ch.thread) |thread| thread.join();
        if (!ch.over) ch.mark(.{ .op = .end, .key = &ch.key }) catch {};
        untame();
        for ([_]c.fd_t{ ch.stop[0], ch.stop[1], ch.fd }) |fd| _ = c.close(fd);
        ch.in.deinit(ch.gpa);
        ch.got.deinit(ch.gpa);
        ch.gpa.destroy(ch);
    }

    /// A message for the app. It waits while the connection is busy.
    pub fn send(ch: *Channel, message: []const u8) !void {
        if (message.len > MOST) return error.TooLarge;
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(message.len), .little);
        // In one mark if there is room, since most are small.
        if (message.len + 4 > PART) {
            try ch.pass(&len);
            return ch.pass(message);
        }
        var own: [PART]u8 = undefined;
        @memcpy(own[0..4], &len);
        @memcpy(own[4..][0..message.len], message);
        try ch.pass(own[0 .. 4 + message.len]);
    }

    /// The next message of the app, or null once it is over. Borrowed until the
    /// next call.
    pub fn receive(ch: *Channel) !?[]const u8 {
        while (true) {
            const waiting = ch.got.items[ch.taken..];
            if (waiting.len >= 4) {
                const len = std.mem.readInt(u32, waiting[0..4], .little);
                if (len > MOST) return error.TooLarge;
                if (waiting.len >= 4 + len) {
                    ch.taken += 4 + len;
                    return waiting[4..][0..len];
                }
            }
            if (!try ch.more()) return null;
        }
    }

    /// Some of the stream as it is, for whoever passes it on.
    pub fn pass(ch: *Channel, bytes: []const u8) !void {
        var left = bytes;
        while (left.len > 0) {
            const n = @min(left.len, PART);
            try ch.mark(.{ .op = .say, .key = &ch.key, .bytes = left[0..n] });
            left = left[n..];
        }
    }

    pub fn take(ch: *Channel) !?[]const u8 {
        ch.taken = ch.got.items.len;
        if (!try ch.more()) return null;
        defer ch.taken = ch.got.items.len;
        return ch.got.items[ch.taken..];
    }

    /// Whether `receive` or `take` has something within this many milliseconds.
    pub fn ready(ch: *Channel, ms: i32) !bool {
        if (std.mem.indexOf(u8, ch.in.items[ch.used..], marks.STOP) != null) return true;
        var poll = [_]c.pollfd{.{ .fd = ch.fd, .events = c.POLL.IN, .revents = 0 }};
        return c.poll(&poll, 1, ms) != 0;
    }

    /// Wait for more of the stream. False once it is over.
    fn more(ch: *Channel) !bool {
        ch.got.replaceRangeAssumeCapacity(0, ch.taken, "");
        ch.taken = 0;
        while (!ch.over) {
            const m = (try ch.next()) orelse {
                ch.over = true;
                break;
            };
            switch (m) {
                .to => |to| if (std.mem.eql(u8, to.key, &ch.key)) {
                    const decoder = std.base64.standard.Decoder;
                    const n = decoder.calcSizeForSlice(to.text) catch return error.Damaged;
                    decoder.decode(try ch.got.addManyAsSlice(ch.gpa, n), to.text) catch return error.Damaged;
                    return true;
                },
                .over => |key| ch.over = std.mem.eql(u8, key, &ch.key),
                .answer => {},
            }
        }
        return false;
    }

    /// The next mark of the terminal. What the user types meanwhile is dropped.
    fn next(ch: *Channel) !?Said {
        while (true) {
            ch.in.replaceRangeAssumeCapacity(0, ch.used, "");
            ch.used = 0;
            while (find(ch.in.items)) |m| {
                ch.used = m.end;
                if (m.said) |said| return said;
                ch.in.replaceRangeAssumeCapacity(0, ch.used, "");
                ch.used = 0;
            }
            if (ch.in.items.len > 2 * PART and std.mem.indexOf(u8, ch.in.items, marks.START) == null) ch.in.clearRetainingCapacity();
            const room = try ch.in.addManyAsSlice(ch.gpa, 64 << 10);
            const n = c.read(ch.fd, room.ptr, room.len);
            ch.in.items.len -= room.len - @as(usize, @intCast(@max(0, n)));
            if (n == 0 or (n < 0 and c.errno(n) != .INTR)) return null;
        }
    }

    fn mark(ch: *Channel, m: marks.App) !void {
        var out: std.Io.Writer.Allocating = .init(ch.gpa);
        defer out.deinit();
        try marks.writeApp(&out.writer, m);
        _ = c.pthread_mutex_lock(&ch.mutex);
        defer _ = c.pthread_mutex_unlock(&ch.mutex);
        var left: []const u8 = out.written();
        while (left.len > 0) {
            const n = c.write(ch.fd, left.ptr, left.len);
            if (n < 0 and c.errno(n) == .INTR) continue;
            if (n <= 0) return error.Gone;
            left = left[@intCast(n)..];
        }
    }

    fn beats(ch: *Channel) void {
        while (true) {
            var poll = [_]c.pollfd{.{ .fd = ch.stop[0], .events = c.POLL.IN, .revents = 0 }};
            if (c.poll(&poll, 1, BEAT) > 0) return;
            ch.mark(.{ .op = .beat, .key = &ch.key }) catch return;
        }
    }
};

/// The first whole mark in here. `said` is null if it is none of these.
fn find(bytes: []const u8) ?struct { said: ?Said, end: usize } {
    const at = std.mem.indexOf(u8, bytes, marks.START) orelse return null;
    const begin = at + marks.START.len;
    const stop = std.mem.indexOfPos(u8, bytes, begin, marks.STOP) orelse return null;
    const end = stop + marks.STOP.len;
    var parts = std.mem.splitScalar(u8, bytes[begin..stop], ';');
    const what = std.meta.stringToEnum(enum { @"for", to, over }, parts.first()) orelse return .{ .said = null, .end = end };
    const key = parts.next() orelse return .{ .said = null, .end = end };
    return .{ .end = end, .said = switch (what) {
        .@"for" => .{ .answer = .{ .id = key, .key = parts.next() orelse "", .has = std.mem.eql(u8, parts.next() orelse "", "have") } },
        .to => .{ .to = .{ .key = key, .text = parts.rest() } },
        .over => .{ .over = key },
    } };
}

pub fn random() ![32]u8 {
    var bytes: [16]u8 = undefined;
    const fd = c.open("/dev/urandom", .{ .CLOEXEC = true });
    if (fd < 0) return error.System;
    defer _ = c.close(fd);
    if (c.read(fd, &bytes, bytes.len) != bytes.len) return error.System;
    return std.fmt.bytesToHex(bytes, .lower);
}

// ── The terminal, and how it was before ───────────────────────────────

var tamed: ?struct { fd: c.fd_t, before: c.termios } = null;
/// The last thing that the terminal hears if something stops the program.
var last_words: [128]u8 = undefined;
var last_len: usize = 0;
const ENDS = [_]c.SIG{ .INT, .TERM, .HUP, .QUIT };

/// Lines would be cut, and the answers of the terminal be shown. Control and C
/// still stops the program.
fn tame(fd: c.fd_t) !void {
    var before: c.termios = undefined;
    if (c.tcgetattr(fd, &before) != 0) return error.System;
    var raw = before;
    raw.lflag.ICANON = false;
    raw.lflag.ECHO = false;
    raw.cc[@intFromEnum(c.V.MIN)] = 1;
    raw.cc[@intFromEnum(c.V.TIME)] = 0;
    if (c.tcsetattr(fd, .DRAIN, &raw) != 0) return error.System;
    tamed = .{ .fd = fd, .before = before };
    var action: c.Sigaction = .{ .handler = .{ .handler = onEnd }, .mask = std.posix.sigemptyset(), .flags = std.posix.SA.RESETHAND };
    for (ENDS) |s| {
        var old: c.Sigaction = undefined;
        _ = c.sigaction(s, &action, &old);
        // The program has its own way to end, and closes the channel there.
        if (old.handler.handler != c.SIG.DFL) _ = c.sigaction(s, &old, null);
    }
}

fn onEnd(s: c.SIG) callconv(.c) void {
    if (tamed) |was| _ = c.write(was.fd, &last_words, last_len);
    untame();
    _ = c.raise(s);
}

fn untame() void {
    const was = tamed orelse return;
    tamed = null;
    last_len = 0;
    _ = c.tcsetattr(was.fd, .NOW, &was.before);
}

test "what the terminal says" {
    const t = std.testing;
    const all = "keys\x1b[A\x1b_vp;1\x1b\\\x1b_vp;for;a1;b2;have\x1b\\\x1b_vp;to;b2;AAAA\x1b\\x\x1b_vp;over;b2\x1b\\\x1b_vp;to;b2;AA";
    var at: usize = 0;
    var i: usize = 0;
    while (find(all[at..])) |m| : (i += 1) {
        at += m.end;
        switch (i) {
            0 => try t.expect(m.said == null),
            1 => try t.expect(m.said.?.answer.has and std.mem.eql(u8, m.said.?.answer.key, "b2")),
            2 => try t.expectEqualStrings("AAAA", m.said.?.to.text),
            3 => try t.expectEqualStrings("b2", m.said.?.over),
            else => unreachable,
        }
    }
    try t.expectEqual(4, i);
}
