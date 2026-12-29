//! Which apps have a name here, and which one shows what kind of file:
//!
//!     ~/.config/viewport/vp.conf
//!         app = notes ~/apps/notes.wasm
//!         open = image/* picture
//!
//! Without a setting, a module NAME.wasm in ~/.local/share/viewport/modules, or
//! beside `vp` in modules/, has its name, and shows what it says that it opens.
const std = @import("std");
const c = std.c;
const grants = @import("grants.zig");
const package = @import("package.zig");
const kinds = @import("kinds.zig");
const Allocator = std.mem.Allocator;

pub const Apps = struct {
    a: Allocator,
    io: std.Io,
    /// The settings, where they are.
    file: []const u8,
    named: std.ArrayList([2][]const u8) = .empty,
    opens: std.ArrayList([2][]const u8) = .empty,
    dirs: []const []const u8,

    /// Everything stays in `a`.
    pub fn load(a: Allocator, io: std.Io) !Apps {
        const config: []const u8 = if (c.getenv("XDG_CONFIG_HOME")) |d| std.mem.span(d) else try grants.absolute(a, "~/.config");
        const data: []const u8 = if (c.getenv("XDG_DATA_HOME")) |d| std.mem.span(d) else try grants.absolute(a, "~/.local/share");
        var dirs: std.ArrayList([]const u8) = .empty;
        try dirs.append(a, try std.fmt.allocPrint(a, "{s}/viewport/modules", .{data}));
        try dirs.append(a, if (c.getenv("VP_MODULES")) |d| std.mem.span(d) else try std.fmt.allocPrint(a, "{s}/modules", .{try std.process.executableDirPathAlloc(io, a)}));
        var out: Apps = .{ .a = a, .io = io, .file = try std.fmt.allocPrint(a, "{s}/viewport/vp.conf", .{config}), .dirs = dirs.items };
        const text = std.Io.Dir.cwd().readFileAlloc(io, out.file, a, .limited(1 << 20)) catch return out;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var n: usize = 0;
        while (lines.next()) |raw| {
            n += 1;
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            out.set(line) catch std.debug.print("vp: line {d} of {s} is not clear\n", .{ n, out.file });
        }
        return out;
    }

    fn set(s: *Apps, line: []const u8) !void {
        const at = std.mem.indexOfScalar(u8, line, '=') orelse return error.Unclear;
        const name = std.mem.trim(u8, line[0..at], " \t");
        const value = std.mem.trim(u8, line[at + 1 ..], " \t");
        const cut = std.mem.indexOfAny(u8, value, " \t") orelse return error.Unclear;
        const pair: [2][]const u8 = .{ value[0..cut], std.mem.trim(u8, value[cut..], " \t") };
        if (std.mem.eql(u8, name, "app")) try s.named.append(s.a, pair) else if (std.mem.eql(u8, name, "open")) try s.opens.append(s.a, pair) else return error.Unclear;
    }

    /// The file or address of the app with this name.
    pub fn find(s: *Apps, name: []const u8) !?[]const u8 {
        for (s.named.items) |n| if (std.mem.eql(u8, n[0], name)) return if (std.mem.indexOf(u8, n[1], "://") != null) n[1] else try grants.absolute(s.a, n[1]);
        if (!plain(name)) return null;
        for (s.dirs) |dir| {
            const path = try std.fmt.allocPrintSentinel(s.a, "{s}/{s}.wasm", .{ dir, name }, 0);
            if (c.access(path, 0) == 0) return path;
        }
        return null;
    }

    /// What the user chose for this kind: the name of an app.
    pub fn chosen(s: *const Apps, kind: []const u8) ?[]const u8 {
        for (s.opens.items) |o| if (kinds.fits(o[0], kind)) return o[1];
        return null;
    }

    /// The file or address of the app that shows this kind.
    pub fn forKind(s: *Apps, kind: []const u8) !?[]const u8 {
        if (s.chosen(kind)) |name| return s.find(name);
        for (s.dirs) |path| {
            var dir = std.Io.Dir.cwd().openDir(s.io, path, .{ .iterate = true }) catch continue;
            defer dir.close(s.io);
            var it = dir.iterate();
            while (it.next(s.io) catch null) |e| {
                if (!std.mem.endsWith(u8, e.name, ".wasm")) continue;
                const module = dir.readFileAlloc(s.io, e.name, std.heap.c_allocator, .limited(package.MOST)) catch continue;
                defer std.heap.c_allocator.free(module);
                const about = (package.aboutOf(s.a, module) catch continue) orelse continue;
                for (about.opens) |o| if (kinds.fits(o, kind)) return try std.fmt.allocPrint(s.a, "{s}/{s}", .{ path, e.name });
            }
        }
        return null;
    }
};

/// Whether this can be a name, and not only a path.
pub fn plain(name: []const u8) bool {
    if (name.len == 0 or name.len > 40) return false;
    for (name) |b| if (!std.ascii.isLower(b) and !std.ascii.isDigit(b) and b != '-') return false;
    return name[0] != '-';
}

/// The program that modules run in, which lies beside this one.
pub fn engine(a: Allocator, io: std.Io) !?[:0]const u8 {
    if (c.getenv("VP_MODULE")) |path| return try a.dupeZ(u8, std.mem.span(path));
    const dir = try std.process.executableDirPathAlloc(io, a);
    const path = try std.fmt.allocPrintSentinel(a, "{s}/vp-module", .{dir}, 0);
    return if (c.access(path, c.X_OK) == 0) path else null;
}
