//! Shells tell the terminal where prompts and output begin only if they are
//! asked to. This asks zsh and bash when they start, without changing any file
//! of the user. fish does it by itself.
const std = @import("std");

const FILES = [_]struct { []const u8, []const u8 }{
    .{ ".zshenv", @embedFile("shell/zshenv") },
    .{ "marks.zsh", @embedFile("shell/marks.zsh") },
    .{ "bashrc", @embedFile("shell/bashrc") },
};

pub const Start = struct { argv: []const []const u8, env: []const []const u8 = &.{} };

/// Put the files where shells can read them. Returns the folder.
pub fn install(a: std.mem.Allocator, io: std.Io) ![]const u8 {
    const base = if (std.c.getenv("XDG_CACHE_HOME")) |d| std.mem.span(d) else try std.fmt.allocPrint(a, "{s}/.cache", .{std.mem.span(std.c.getenv("HOME") orelse return error.NoHome)});
    const dir = try std.fmt.allocPrint(a, "{s}/viewport/shell", .{base});
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    for (FILES) |f| try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, f[0] }), .data = f[1] });
    return dir;
}

/// How to start this command so that it gets them. Only a shell on its own.
pub fn start(a: std.mem.Allocator, dir: []const u8, argv: []const []const u8) !Start {
    if (argv.len != 1) return .{ .argv = argv };
    const name = std.fs.path.basename(argv[0]);
    if (std.mem.eql(u8, name, "zsh")) {
        var env: std.ArrayList([]const u8) = .empty;
        try env.append(a, try std.fmt.allocPrint(a, "ZDOTDIR={s}", .{dir}));
        if (std.c.getenv("ZDOTDIR")) |old| try env.append(a, try std.fmt.allocPrint(a, "VP_ZDOTDIR={s}", .{std.mem.span(old)}));
        return .{ .argv = argv, .env = env.items };
    }
    if (std.mem.eql(u8, name, "bash")) return .{ .argv = try a.dupe([]const u8, &.{ argv[0], "--rcfile", try std.fmt.allocPrint(a, "{s}/bashrc", .{dir}) }) };
    return .{ .argv = argv };
}
