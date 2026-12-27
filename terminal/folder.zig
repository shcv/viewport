//! A folder that an app was given, and nothing beside it. Each part of a path
//! is opened from the one before and must not be a link, so there is no moment
//! in which something could be exchanged for a way out.
const std = @import("std");
const c = std.c;
const Allocator = std.mem.Allocator;
const child = @import("child.zig");

pub const Error = error{ Missing, Denied, Exists, NotAFolder, NotAFile, NotEmpty, BadPath, TooLarge, Full, System, OutOfMemory };

pub const MOST_FILE = 32 << 20;
/// Of folders that belong to an app.
pub const MOST_ALL = 1 << 30;
const MOST_ENTRIES = 20_000;

pub const Entry = struct {
    name: []const u8,
    folder: bool,
    size: u64,
    /// Milliseconds since 1970.
    changed: i64,
};

pub const Folder = struct {
    fd: c.fd_t,
    write: bool,
    /// How much it may hold, for a folder of the app.
    limit: ?u64 = null,
    used: ?u64 = null,

    pub fn open(path: []const u8, may_write: bool) Error!Folder {
        var buffer: [4096]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&buffer, "{s}", .{path}, 0) catch return error.BadPath;
        // This one may be a link: the user named it.
        const fd = c.open(name, .{ .DIRECTORY = true, .CLOEXEC = true });
        return if (fd < 0) failure() else .{ .fd = fd, .write = may_write };
    }

    pub fn close(f: *Folder) void {
        _ = c.close(f.fd);
    }

    const Place = struct {
        dir: c.fd_t,
        name: [256:0]u8,

        fn close(p: *const Place, f: *const Folder) void {
            if (p.dir != f.fd) _ = c.close(p.dir);
        }
    };

    /// The folder that something is in, and its name there. "." for the top.
    fn find(f: *const Folder, path: []const u8) Error!Place {
        var out: Place = .{ .dir = f.fd, .name = undefined };
        errdefer out.close(f);
        if (path.len > 4096 or !std.unicode.utf8ValidateSlice(path)) return error.BadPath;
        var name: []const u8 = "";
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".")) {
                if (path.len == 0 or (std.mem.eql(u8, path, "."))) break;
                return error.BadPath;
            }
            if (std.mem.eql(u8, part, "..") or part.len > 255 or std.mem.indexOfScalar(u8, part, 0) != null) return error.BadPath;
            if (name.len > 0) try enterPlace(&out, f, name);
            name = part;
        }
        if (name.len == 0) name = ".";
        @memcpy(out.name[0..name.len], name);
        out.name[name.len] = 0;
        return out;
    }

    fn descend(dir: c.fd_t, name: []const u8) Error!c.fd_t {
        var buffer: [256:0]u8 = undefined;
        @memcpy(buffer[0..name.len], name);
        buffer[name.len] = 0;
        const fd = c.openat(dir, &buffer, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true });
        return if (fd < 0) failure() else fd;
    }

    pub fn list(f: *const Folder, a: Allocator, path: []const u8) Error![]Entry {
        const p = try f.find(path);
        defer p.close(f);
        const fd = try descend(p.dir, std.mem.sliceTo(&p.name, 0));
        const dir = c.fdopendir(fd) orelse {
            _ = c.close(fd);
            return error.System;
        };
        defer _ = c.closedir(dir);
        var out: std.ArrayList(Entry) = .empty;
        while (c.readdir(dir)) |e| {
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.name)), 0);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            // Those cannot be said in JSON, and so not be asked for.
            if (!std.unicode.utf8ValidateSlice(name)) continue;
            const s = stat(fd, @ptrCast(&e.name)) catch continue;
            if (s.kind == .other) continue;
            if (out.items.len >= MOST_ENTRIES) return error.TooLarge;
            try out.append(a, .{ .name = try a.dupe(u8, name), .folder = s.kind == .folder, .size = s.size, .changed = s.changed });
        }
        std.mem.sort(Entry, out.items, {}, struct {
            fn before(_: void, x: Entry, y: Entry) bool {
                if (x.folder != y.folder) return x.folder;
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.before);
        return out.items;
    }

    pub fn read(f: *const Folder, gpa: Allocator, path: []const u8) Error![]u8 {
        const p = try f.find(path);
        defer p.close(f);
        // Without waiting, in case it is a pipe.
        const fd = c.openat(p.dir, &p.name, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true });
        if (fd < 0) return failure();
        defer _ = c.close(fd);
        const s = try stat(fd, "");
        if (s.kind != .file) return error.NotAFile;
        if (s.size > MOST_FILE) return error.TooLarge;
        return child.readRest(gpa, fd, MOST_FILE, null) catch |err| switch (err) {
            error.TooLarge => error.TooLarge,
            error.OutOfMemory => error.OutOfMemory,
            else => error.System,
        };
    }

    /// The whole file, or at its end. A whole one is there at once or not at
    /// all, also if the computer stops.
    pub fn put(f: *Folder, path: []const u8, data: []const u8, at_end: bool) Error!void {
        const p = try f.change(path);
        defer p.close(f);
        const before: u64 = if (stat(p.dir, &p.name)) |s| (if (s.kind == .file) s.size else return error.NotAFile) else |err| if (err == error.Missing) 0 else return err;
        const size = if (at_end) before + data.len else data.len;
        if (size > MOST_FILE) return error.TooLarge;
        if (f.limit) |most| {
            const used = f.used orelse try measure(f.fd, 0);
            f.used = used;
            if (used - @min(used, before) + size > most) return error.Full;
        }
        if (at_end) {
            const fd = c.openat(p.dir, &p.name, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, @as(c.mode_t, 0o666));
            if (fd < 0) return failure();
            defer _ = c.close(fd);
            if ((try stat(fd, "")).kind != .file) return error.NotAFile;
            child.writeAll(fd, data) catch return failure();
        } else {
            var other: [64]u8 = undefined;
            const name = std.fmt.bufPrintSentinel(&other, ".vp-{d}-{x}.part", .{ c.getpid(), @intFromPtr(f) }, 0) catch unreachable;
            const fd = c.openat(p.dir, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(c.mode_t, 0o666));
            if (fd < 0) return failure();
            errdefer _ = c.unlinkat(p.dir, name, 0);
            const written = if (child.writeAll(fd, data)) c.fsync(fd) == 0 else |_| false;
            const why: Error = if (written) error.System else failure();
            // It keeps the rights that the old one had.
            if (before > 0 or size == 0) if (mode(p.dir, &p.name)) |m| {
                _ = c.fchmod(fd, m);
            };
            _ = c.close(fd);
            if (!written) return why;
            if (c.renameat(p.dir, name, p.dir, &p.name) != 0) return failure();
        }
        if (f.used) |*used| used.* = used.* - @min(used.*, before) + size;
    }

    pub fn make(f: *Folder, path: []const u8) Error!void {
        const p = try f.change(path);
        defer p.close(f);
        if (c.mkdirat(p.dir, &p.name, 0o777) != 0) return failure();
    }

    /// A file, or a folder with nothing in it.
    pub fn remove(f: *Folder, path: []const u8) Error!void {
        const p = try f.change(path);
        defer p.close(f);
        const s = try stat(p.dir, &p.name);
        if (c.unlinkat(p.dir, &p.name, if (s.kind == .folder) c.AT.REMOVEDIR else 0) != 0) return failure();
        if (f.used) |*used| used.* -= @min(used.*, s.size);
    }

    fn change(f: *Folder, path: []const u8) Error!Place {
        if (!f.write) return error.Denied;
        const p = try f.find(path);
        if (std.mem.eql(u8, std.mem.sliceTo(&p.name, 0), ".")) return error.BadPath;
        return p;
    }
};

fn enterPlace(out: *Folder.Place, f: *const Folder, name: []const u8) Error!void {
    const next = try Folder.descend(out.dir, name);
    out.close(f);
    out.dir = next;
}

const Stat = struct { kind: enum { file, folder, other }, size: u64, changed: i64 };

/// Of something in `dir` without following a link, or of `dir` itself.
fn stat(dir: c.fd_t, name: [*:0]const u8) Error!Stat {
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var s: linux.Statx = undefined;
        if (c.statx(dir, name, linux.AT.SYMLINK_NOFOLLOW | @as(u32, if (name[0] == 0) linux.AT.EMPTY_PATH else 0), .{ .TYPE = true, .MODE = true, .SIZE = true, .MTIME = true }, &s) != 0) return failure();
        return .{
            .kind = if (linux.S.ISREG(s.mode)) .file else if (linux.S.ISDIR(s.mode)) .folder else .other,
            .size = if (linux.S.ISREG(s.mode)) s.size else 0,
            .changed = s.mtime.sec * 1000 + s.mtime.nsec / 1000_000,
        };
    }
    return error.System;
}

fn mode(dir: c.fd_t, name: [*:0]const u8) ?c.mode_t {
    if (@import("builtin").os.tag != .linux) return null;
    var s: std.os.linux.Statx = undefined;
    if (c.statx(dir, name, std.os.linux.AT.SYMLINK_NOFOLLOW, .{ .MODE = true }, &s) != 0) return null;
    return s.mode & 0o777;
}

/// The size of all files in it.
fn measure(dir: c.fd_t, depth: u32) Error!u64 {
    if (depth > 64) return error.System;
    const fd = try Folder.descend(dir, ".");
    const all = c.fdopendir(fd) orelse {
        _ = c.close(fd);
        return error.System;
    };
    defer _ = c.closedir(all);
    var out: u64 = 0;
    while (c.readdir(all)) |e| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.name)), 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const s = stat(fd, @ptrCast(&e.name)) catch continue;
        out += s.size;
        if (s.kind != .folder) continue;
        const inner = try Folder.descend(fd, name);
        defer _ = c.close(inner);
        out += try measure(inner, depth + 1);
    }
    return out;
}

fn failure() Error {
    return switch (c.errno(-1)) {
        .NOENT => error.Missing,
        .ACCES, .PERM, .ROFS => error.Denied,
        // A link counts as something that is not there for the app.
        .LOOP => error.Denied,
        .EXIST => error.Exists,
        .NOTDIR => error.NotAFolder,
        .ISDIR => error.NotAFile,
        .NOTEMPTY => error.NotEmpty,
        .NAMETOOLONG, .INVAL => error.BadPath,
        .NOSPC, .DQUOT => error.Full,
        else => error.System,
    };
}

const t = std.testing;

test "only what is in the folder" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "in/sub");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "secret", .data = "no" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "in/a", .data = "one" });
    try tmp.dir.symLink(t.io, "../secret", "in/link", .{});
    try tmp.dir.symLink(t.io, "..", "in/up", .{});
    var buffer: [4096]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(t.io, &buffer)];
    const path = try std.fmt.allocPrint(t.allocator, "{s}/in", .{base});
    defer t.allocator.free(path);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var f: Folder = try .open(path, true);
    defer f.close();
    for ([_][]const u8{ "../secret", "/etc/passwd", "link", "up/secret", "sub/../../secret", "sub//x", "./a", "a/", "a\x00b" }) |bad| {
        if (f.read(a, bad)) |_| {
            std.debug.print("{s}\n", .{bad});
            return error.Escaped;
        } else |_| {}
        if (std.mem.eql(u8, bad, "link")) continue;
        if (f.put(bad, "x", false)) |_| return error.Escaped else |_| {}
    }
    // What a link points at stays as it is.
    for ([_]bool{ false, true }) |at_end| try t.expectError(error.NotAFile, f.put("link", "x", at_end));
    const secret = try tmp.dir.readFileAlloc(t.io, "secret", a, .unlimited);
    try t.expectEqualStrings("no", secret);

    const all = try f.list(a, "");
    try t.expectEqual(2, all.len);
    try t.expectEqualStrings("sub", all[0].name);
    try t.expect(all[1].size == 3 and all[1].changed > 1_700_000_000_000);
    try f.put("a", " two", true);
    try t.expectEqualStrings("one two", try f.read(a, "a"));
    try f.put("sub/b", "x", false);
    try t.expectError(error.NotEmpty, f.remove("sub"));
    try f.remove("sub/b");
    try f.remove("sub");
    try t.expectError(error.Missing, f.read(a, "sub/b"));
    try f.make("new");
    try t.expectError(error.Exists, f.make("new"));
    try t.expectError(error.NotAFile, f.read(a, "new"));
    try t.expectError(error.BadPath, f.remove(""));

    var only: Folder = try .open(path, false);
    defer only.close();
    try t.expectEqualStrings("one two", try only.read(a, "a"));
    inline for (.{ only.put("a", "", false), only.put("c", "", true), only.make("d"), only.remove("a") }) |done| try t.expectError(error.Denied, done);

    var small: Folder = try .open(path, true);
    defer small.close();
    small.limit = 10;
    try t.expectError(error.Full, small.put("c", "1234", false));
    try small.put("c", "123", false);
    try t.expectError(error.Full, small.put("a", "1", true));
    try small.put("a", "", false);
    try small.put("c", "1234567890", false);
}
