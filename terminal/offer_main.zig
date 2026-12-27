//! `vp offer` as a small program, `vp-offer`, for servers.
const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    var args: std.ArrayList([]const u8) = .empty;
    const a = init.arena.allocator();
    var all = try init.minimal.args.iterateAllocator(a);
    _ = all.next();
    while (all.next()) |arg| try args.append(a, arg);
    return @import("offer.zig").run(init.io, args.items);
}
