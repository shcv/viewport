//! `vp offer`: shows an app in the terminal that this runs in, also over SSH,
//! and connects it to a command here.
const std = @import("std");
const vp = @import("viewport");
const c = std.c;
const child = @import("child.zig");
const Talk = @import("talk.zig").Talk;
const gpa = std.heap.c_allocator;

const HELP =
    \\vp offer APP.wasm [-- COMMAND...] - show an app in this terminal, also over SSH
    \\
    \\The app runs where the terminal is, and whoever sits there decides what it may
    \\have. COMMAND runs here. What it writes is for the app, and what it reads is
    \\from the app: messages, each with its length before it (4 bytes, little-endian).
    \\The app has them from a want with the interface "program" (vp run --help).
    \\
    \\It ends with 3 if this terminal cannot show apps, so that something else can be done:
    \\  vp offer app.wasm -- ./server || [ $? -ne 3 ] || ./text-version
    \\
;

fn complain(comptime format: []const u8, args: anytype) u8 {
    std.debug.print("vp: " ++ format ++ "\n", args);
    return 1;
}

pub fn run(io: std.Io, args: []const []const u8) !u8 {
    if (args.len == 0 or std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "-h")) {
        try std.Io.File.stdout().writeStreamingAll(io, HELP);
        return if (args.len == 0) 2 else 0;
    }
    const apart = args.len > 1;
    if (apart and (!std.mem.eql(u8, args[1], "--") or args.len == 2)) return complain("the command comes after --. See vp offer --help", .{});
    const app = std.Io.Dir.cwd().readFileAlloc(io, args[0], gpa, .limited(64 << 20)) catch |err| return complain("{s} cannot be read: {t}", .{ args[0], err });
    defer gpa.free(app);
    if (!std.mem.startsWith(u8, app, "\x00asm")) return complain("{s} is not a WebAssembly module", .{args[0]});
    const ch = (try vp.offer.offer(gpa, app)) orelse {
        std.debug.print("vp: this terminal cannot show apps\n", .{});
        return 3;
    };
    defer ch.close();
    if (!apart) {
        while (try ch.take()) |_| {}
        return 0;
    }
    var p = child.Child.start(gpa, args[2..], .{}) catch return complain("{s} cannot be run", .{args[2]});
    defer p.kill();
    // A command that ended is noticed when it is read from.
    _ = c.sigaction(.PIPE, &.{ .handler = .{ .handler = c.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 }, null);
    var talk: Talk = .init(p.out, p.in);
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
