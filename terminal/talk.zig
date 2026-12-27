//! What an app and a program say to each other: messages with their length
//! before them (4 bytes, little-endian), over a pipe each way. The program is
//! the one that offered the app, or a command that the user put there instead.
const std = @import("std");
const c = std.c;
const child = @import("child.zig");
const gpa = std.heap.c_allocator;

/// Of one message.
pub const MOST = 16 << 20;

pub const Talk = struct {
    in: c.fd_t,
    out: c.fd_t,
    process: ?child.Child = null,
    /// From the program, and for it.
    got: std.ArrayList(u8) = .empty,
    saying: std.ArrayList(u8) = .empty,
    over: bool = false,

    pub fn init(in: c.fd_t, out: c.fd_t) Talk {
        for ([_]c.fd_t{ in, out }) |fd| _ = c.fcntl(fd, c.F.SETFL, c.fcntl(fd, c.F.GETFL) | @as(c_int, @bitCast(c.O{ .NONBLOCK = true })));
        return .{ .in = in, .out = out };
    }

    pub fn start(line: []const u8) !Talk {
        const p: child.Child = try .start(gpa, &.{ "/bin/sh", "-c", line }, .{});
        var talk: Talk = .init(p.out, p.in);
        talk.process = p;
        return talk;
    }

    pub fn close(talk: *Talk) void {
        if (talk.process) |*p| p.kill();
        talk.got.deinit(gpa);
        talk.saying.deinit(gpa);
    }

    pub fn say(talk: *Talk, message: []const u8) !void {
        if (talk.over) return error.Ended;
        if (message.len > MOST) return error.TooLarge;
        if (talk.saying.items.len > MOST) return error.Busy;
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(message.len), .little);
        try talk.saying.appendSlice(gpa, &len);
        try talk.saying.appendSlice(gpa, message);
    }

    /// The next message, if it is here, to be given back with `done`.
    pub fn next(talk: *Talk) !?[]const u8 {
        if (talk.got.items.len >= 4) {
            const len = std.mem.readInt(u32, talk.got.items[0..4], .little);
            if (len > MOST) return error.TooLarge;
            if (talk.got.items.len >= 4 + len) return talk.got.items[4..][0..len];
        }
        return if (talk.over) error.Ended else null;
    }

    pub fn done(talk: *Talk, message: []const u8) void {
        talk.got.replaceRangeAssumeCapacity(0, 4 + message.len, "");
    }

    /// What to wait for. The rest stays in the program.
    pub fn polls(talk: *const Talk) [2]c.pollfd {
        const reads = !talk.over and talk.got.items.len < 4 + MOST;
        return .{ .{ .fd = if (reads) talk.in else -1, .events = c.POLL.IN, .revents = 0 }, .{ .fd = if (talk.saying.items.len > 0 and !talk.over) talk.out else -1, .events = c.POLL.OUT, .revents = 0 } };
    }

    pub fn pump(talk: *Talk) !void {
        while (talk.saying.items.len > 0 and !talk.over) {
            const n = c.write(talk.out, talk.saying.items.ptr, talk.saying.items.len);
            if (n <= 0) {
                if (c.errno(n) == .PIPE) talk.over = true;
                break;
            }
            talk.saying.replaceRangeAssumeCapacity(0, @intCast(n), "");
        }
        while (talk.got.items.len < 4 + MOST and !talk.over) {
            const room = try talk.got.addManyAsSlice(gpa, 64 << 10);
            const n = c.read(talk.in, room.ptr, room.len);
            talk.got.items.len -= room.len - @as(usize, @intCast(@max(0, n)));
            if (n == 0) talk.over = true;
            if (n <= 0) break;
        }
    }
};
