//! Offers an app to the terminal that this runs in, where that is on another
//! computer, and connects it to a command here.
const std = @import("std");
const vp = @import("viewport");
const c = std.c;
const Talk = @import("talk.zig").Talk;
const gpa = std.heap.c_allocator;

pub fn run(app: []const u8, args: []const []const u8, program: ?[]const u8) !u8 {
    const ch = (try vp.offer.offer(gpa, app, args)) orelse {
        std.debug.print("vp: this terminal did not take the app\n", .{});
        return 3;
    };
    defer ch.close();
    const line = program orelse {
        while (try ch.take()) |_| {}
        return 0;
    };
    // A command that ended is noticed when it is read from.
    _ = c.sigaction(.PIPE, &.{ .handler = .{ .handler = c.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 }, null);
    var talk: Talk = try .start(line);
    defer talk.close();
    while (true) {
        const its = talk.polls();
        var fds = [_]c.pollfd{ its[0], its[1], .{ .fd = if (talk.saying.items.len < 1 << 20) ch.fd else -1, .events = c.POLL.IN, .revents = 0 } };
        const here = fds[2].fd >= 0 and try ch.ready(0);
        if (!here and c.poll(&fds, 3, -1) < 0) continue;
        try talk.pump();
        if (talk.got.items.len > 0) {
            try ch.pass(talk.got.items);
            talk.got.clearRetainingCapacity();
        }
        if (talk.over) return 0;
        if (here or fds[2].revents != 0) try talk.saying.appendSlice(gpa, (try ch.take()) orelse return 0);
    }
}
