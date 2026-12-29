//! `vp` without a window or graphics, in one file, for servers. It shows files
//! and offers apps to the terminal that it runs in, which does the rest.
const std = @import("std");

pub const SMALL = true;

pub fn main(init: std.process.Init) !u8 {
    var args: std.ArrayList([]const u8) = .empty;
    const a = init.arena.allocator();
    var all = try init.minimal.args.iterateAllocator(a);
    _ = all.next();
    while (all.next()) |arg| try args.append(a, arg);
    return switch (try @import("command.zig").run(a, init.io, args.items, null)) {
        .code => |code| code,
        .terminal, .window => none: {
            std.debug.print("vp: this terminal cannot show it, and this small vp has no window\n", .{});
            break :none 3;
        },
    };
}
