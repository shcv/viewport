//! Frames over a Unix stream socket (specs/transport.md §3.2, specs/remote.md).
//! The only transport in Zig so far, and only what one app and one viewer need.
//! Nothing here trusts the other side: a length is checked before any memory
//! is taken for it.
const std = @import("std");
const c = std.c;
const wire = @import("wire.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;

/// The largest payload taken from the other side.
/// A picture of 4000 by 4000 fits, and modules have the same limit.
pub const MAX_PAYLOAD = 64 << 20;

pub const Error = error{ BadFrame, BadVersion, TooLarge, Truncated, Disconnected, System, OutOfMemory };

pub const Message = struct {
    header: types.FrameHeader,
    /// The caller frees it.
    payload: []u8,
};

pub const Conn = struct {
    fd: c.fd_t,
    max: usize = MAX_PAYLOAD,
    /// What went each way, headers included.
    sent: u64 = 0,
    received: u64 = 0,

    pub fn connect(path: []const u8) Error!Conn {
        const fd = try socket();
        errdefer _ = c.close(fd);
        var addr = try address(path);
        while (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) != 0) if (c.errno(-1) != .INTR) return error.System;
        return .{ .fd = fd };
    }

    pub fn close(self: *Conn) void {
        _ = c.close(self.fd);
    }

    /// All of it, however many writes that takes.
    pub fn send(self: *Conn, bytes: []const u8) Error!void {
        var left = bytes;
        while (left.len > 0) {
            // No signal if the other side has gone: that is an error here.
            const n = c.send(self.fd, left.ptr, left.len, c.MSG.NOSIGNAL);
            if (n < 0) switch (c.errno(n)) {
                .INTR => continue,
                .PIPE, .CONNRESET => return error.Disconnected,
                else => return error.System,
            };
            left = left[@intCast(n)..];
            self.sent += @intCast(n);
        }
    }

    /// Fill `into`. False if the other side closed before the first byte.
    fn fill(self: *Conn, into: []u8) Error!bool {
        var at: usize = 0;
        while (at < into.len) {
            const n = c.read(self.fd, into[at..].ptr, into.len - at);
            if (n < 0) switch (c.errno(n)) {
                .INTR => continue,
                .CONNRESET => return error.Disconnected,
                else => return error.System,
            };
            if (n == 0) return if (at == 0) false else error.Truncated;
            at += @intCast(n);
            self.received += @intCast(n);
        }
        return true;
    }

    /// The next message, or null once the other side has closed. After an
    /// error the stream cannot be followed any further, so close it.
    pub fn receive(self: *Conn, gpa: Allocator) Error!?Message {
        var head: [wire.HEADER_SIZE]u8 = undefined;
        if (!try self.fill(&head)) return null;
        const header = wire.decodeHeader(&head) orelse return error.BadFrame;
        if (header.version != types.PROTOCOL_VERSION) return error.BadVersion;
        if (header.length > self.max) return error.TooLarge;
        const payload = try gpa.alloc(u8, header.length);
        errdefer gpa.free(payload);
        if (header.length > 0 and !try self.fill(payload)) return error.Truncated;
        return .{ .header = header, .payload = payload };
    }

    /// Whether there is something to read within this many milliseconds.
    /// Negative: wait for as long as it takes.
    pub fn ready(self: *const Conn, ms: i32) Error!bool {
        var fds = [_]c.pollfd{.{ .fd = self.fd, .events = c.POLL.IN, .revents = 0 }};
        while (true) {
            const n = c.poll(&fds, 1, ms);
            if (n >= 0) return n > 0;
            if (c.errno(n) != .INTR) return error.System;
        }
    }
};

/// Wait until one of them has something to read, or until so many milliseconds
/// have passed. Negative: for as long as it takes. False if nothing has.
pub fn wait(conns: []const *const Conn, ms: i32) Error!bool {
    var fds: [64]c.pollfd = undefined;
    if (conns.len > fds.len) return error.TooLarge;
    for (conns, fds[0..conns.len]) |conn, *fd| fd.* = .{ .fd = conn.fd, .events = c.POLL.IN, .revents = 0 };
    while (true) {
        const n = c.poll(&fds, @intCast(conns.len), ms);
        if (n >= 0) return n > 0;
        if (c.errno(n) != .INTR) return error.System;
    }
}

pub const Listener = struct {
    fd: c.fd_t,

    /// Replaces a socket left behind at `path`, but no other kind of file.
    pub fn init(path: []const u8) Error!Listener {
        const fd = try socket();
        errdefer _ = c.close(fd);
        var addr = try address(path);
        const at: [*:0]const u8 = @ptrCast(&addr.path);
        var info: std.os.linux.Statx = undefined;
        if (std.os.linux.statx(c.AT.FDCWD, at, c.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &info) == 0) {
            if (!c.S.ISSOCK(info.mode)) return error.System;
            _ = c.unlink(at);
        }
        // Only for this user, from the moment it exists (transport.md §8.1).
        const before = c.umask(0o177);
        defer _ = c.umask(before);
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) != 0) return error.System;
        if (c.listen(fd, 1) != 0) return error.System;
        return .{ .fd = fd };
    }

    pub fn accept(self: *Listener) Error!Conn {
        while (true) {
            const fd = c.accept(self.fd, null, null);
            if (fd >= 0) return .{ .fd = fd };
            if (c.errno(fd) != .INTR) return error.System;
        }
    }

    pub fn close(self: *Listener) void {
        _ = c.close(self.fd);
    }
};

/// Two connected ends, for tests and demos.
pub fn pair() Error![2]Conn {
    var fds: [2]c.fd_t = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0, &fds) != 0) return error.System;
    return .{ .{ .fd = fds[0] }, .{ .fd = fds[1] } };
}

fn socket() Error!c.fd_t {
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0);
    return if (fd < 0) error.System else fd;
}

fn address(path: []const u8) Error!c.sockaddr.un {
    var addr: c.sockaddr.un = .{ .path = @splat(0) };
    if (path.len == 0 or path.len >= addr.path.len) return error.System;
    @memcpy(addr.path[0..path.len], path);
    return addr;
}

test "frames survive partial reads and writes, and bad ones are refused" {
    const t = std.testing;
    var ends = try pair();
    defer ends[1].close();

    // Far more than a socket holds, so both sides have to go round.
    const big = try t.allocator.alloc(u8, 3 << 20);
    defer t.allocator.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 31);
    const frame = try wire.encodeFrame(t.allocator, .patch, big, 5, 6);
    defer t.allocator.free(frame);
    const Writer = struct {
        fn run(conn: *Conn, bytes: []const u8) void {
            // In pieces, one of them inside the header.
            conn.send(bytes[0..7]) catch {};
            conn.send(bytes[7..]) catch {};
            conn.close();
        }
    };
    const thread = try std.Thread.spawn(.{}, Writer.run, .{ &ends[0], frame });
    const got = (try ends[1].receive(t.allocator)).?;
    defer t.allocator.free(got.payload);
    thread.join();
    try t.expectEqual(@as(u64, 6), got.header.seq);
    try t.expectEqualSlices(u8, big, got.payload);
    try t.expectEqual(@as(?Message, null), try ends[1].receive(t.allocator));

    const cases = [_]struct { bytes: []const u8, max: usize = MAX_PAYLOAD, err: Error }{
        .{ .bytes = "not a viewport frame at all....", .err = error.BadFrame },
        .{ .bytes = &wire.encodeHeader(.tree, 0xffff_ffff, 0, 0), .err = error.TooLarge },
        .{ .bytes = &wire.encodeHeader(.tree, 101, 0, 0), .max = 100, .err = error.TooLarge },
        .{ .bytes = &wire.encodeHeader(.tree, 4, 0, 0), .err = error.Truncated },
        .{ .bytes = wire.encodeHeader(.tree, 4, 0, 0)[0..10], .err = error.Truncated },
        .{ .bytes = &[_]u8{ 'V', 'P', 99 } ++ [_]u8{2} ++ [_]u8{0} ** 20, .err = error.BadVersion },
    };
    for (cases) |case| {
        var two = try pair();
        defer two[1].close();
        two[1].max = case.max;
        try two[0].send(case.bytes);
        two[0].close();
        try t.expectError(case.err, two[1].receive(t.allocator));
    }
}
