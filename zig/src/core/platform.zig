// platform.zig — The few operating system services the library itself uses:
// environment variables, file checks and a monotonic clock.
//
// Zig 0.16 passes an `Io` value to every file and clock call. Embedding
// callers should not have to supply one just to lay out or paint a tree, so
// the library uses the standard single-threaded instance here. On targets
// without an operating system (the browser), every service reports "absent".

const std = @import("std");
const builtin = @import("builtin");

const has_os = builtin.os.tag != .freestanding;

pub fn io() std.Io {
    if (!has_os) @compileError("no I/O on this target");
    return std.Io.Threaded.global_single_threaded.io();
}

/// Borrowed from the process environment; do not free.
pub fn getenv(name: [*:0]const u8) ?[]const u8 {
    if (!has_os or !builtin.link_libc) return null;
    return std.mem.span(std.c.getenv(name) orelse return null);
}

pub fn pathExists(path: []const u8) bool {
    if (!has_os) return false;
    std.Io.Dir.cwd().access(io(), path, .{}) catch return false;
    return true;
}

/// Creates parent directories as needed.
pub fn writeFile(path: []const u8, data: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io(), dir);
    try cwd.writeFile(io(), .{ .sub_path = path, .data = data });
}

/// Measures elapsed time. Reads zero where there is no clock.
pub const Timer = struct {
    start_ns: i96,

    pub fn start() Timer {
        return .{ .start_ns = now() };
    }

    pub fn read(self: Timer) u64 {
        return @intCast(@max(0, now() - self.start_ns));
    }

    fn now() i96 {
        if (!has_os) return 0;
        return std.Io.Timestamp.now(io(), .awake).nanoseconds;
    }
};
