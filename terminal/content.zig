//! A file that an app was asked to show. It is open here, so the app needs no
//! path, and never hears more of it than its name.
const std = @import("std");
const c = std.c;
const child = @import("child.zig");

pub const Content = struct {
    fd: c.fd_t,
    /// Without folders.
    name: []const u8,
    kind: []const u8,
    size: u64,

    /// Strings are borrowed.
    pub fn file(path: [:0]const u8, kind: []const u8) !Content {
        const fd = c.open(path, .{ .CLOEXEC = true });
        if (fd < 0) return error.Missing;
        errdefer _ = c.close(fd);
        const end = c.lseek(fd, 0, c.SEEK.END);
        if (end < 0) return error.NotAFile;
        return .{ .fd = fd, .name = std.fs.path.basename(path), .kind = kind, .size = @intCast(end) };
    }

    /// Of what came from elsewhere. It is in no folder.
    pub fn of(name: []const u8, kind: []const u8, bytes: []const u8) !Content {
        const fd = if (@import("builtin").os.tag == .linux) c.memfd_create("content", 1) else hidden: {
            var path = "/tmp/vp-XXXXXX".*;
            const fd = mkstemp(&path);
            _ = c.unlink(&path);
            break :hidden fd;
        };
        if (fd < 0) return error.System;
        errdefer _ = c.close(fd);
        try child.writeAll(fd, bytes);
        return .{ .fd = fd, .name = name, .kind = kind, .size = bytes.len };
    }

    pub fn close(k: *const Content) void {
        _ = c.close(k.fd);
    }

    /// From any thread.
    pub fn read(k: *const Content, a: std.mem.Allocator, at: u64, len: u64) ![]u8 {
        if (at >= k.size) return a.alloc(u8, 0);
        const out = try a.alloc(u8, @intCast(@min(len, k.size - at)));
        var n: usize = 0;
        while (n < out.len) {
            const got = c.pread(k.fd, out[n..].ptr, out.len - n, @intCast(at + n));
            if (got < 0) return error.System;
            // It became shorter meanwhile.
            if (got == 0) break;
            n += @intCast(got);
        }
        return out[0..n];
    }
};

extern "c" fn mkstemp(template: [*:0]u8) c.fd_t;
