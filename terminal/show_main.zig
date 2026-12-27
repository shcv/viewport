//! `vp show` as a small program, `vp-show`, which needs no window or graphics.
const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    var args: std.ArrayList([]const u8) = .empty;
    const a = init.arena.allocator();
    var all = try init.minimal.args.iterateAllocator(a);
    _ = all.next();
    while (all.next()) |arg| try args.append(a, arg);
    return @import("show.zig").run(init.gpa, init.io, args.items);
}
