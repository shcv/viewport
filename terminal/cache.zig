//! Files that can be made again, in the user's cache.
const std = @import("std");
const c = std.c;
const gpa = std.heap.c_allocator;

pub fn folder(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    const base: []const u8 = if (c.getenv("XDG_CACHE_HOME")) |d| std.mem.span(d) else try @import("grants.zig").absolute(a, "~/.cache");
    return std.fmt.allocPrint(a, "{s}/viewport/{s}", .{ base, name });
}

/// Write a file there. When the folder has more than `most` bytes, the files
/// that were not used for longest make room.
pub fn keep(io: std.Io, file: []const u8, bytes: []const u8, most: u64) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const path = std.fs.path.dirname(file).?;
    try @import("broker.zig").makeAll(path);
    const cwd = std.Io.Dir.cwd();
    const part = try std.fmt.allocPrint(a, "{s}.{d}.part", .{ file, c.getpid() });
    try cwd.writeFile(io, .{ .sub_path = part, .data = bytes });
    try cwd.rename(part, cwd, file, io);
    const Old = struct { name: []const u8, size: u64, at: i96 };
    var all: std.ArrayList(Old) = .empty;
    var dir = try cwd.openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        const s = dir.statFile(io, e.name, .{}) catch continue;
        try all.append(a, .{ .name = try a.dupe(u8, e.name), .size = s.size, .at = s.mtime.nanoseconds });
    }
    std.mem.sort(Old, all.items, {}, struct {
        fn newer(_: void, x: Old, y: Old) bool {
            return x.at > y.at;
        }
    }.newer);
    var sum: u64 = 0;
    for (all.items) |old| {
        sum += old.size;
        if (sum > most and !std.mem.eql(u8, old.name, std.fs.path.basename(file))) dir.deleteFile(io, old.name) catch {};
    }
}
