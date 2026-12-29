//! Code for this computer, made out of modules by `vp-compile` before they
//! first run (specs/modules.md §1). It is kept in the user's cache, and nothing
//! that came from elsewhere is ever taken for it. Which compiler it is, only
//! that program and `vp-module` know.
const std = @import("std");
const c = std.c;
const child = @import("child.zig");
const cache = @import("cache.zig");
const gpa = std.heap.c_allocator;

const MOST = 512 << 20;
const KEPT = 1 << 30;

/// Set by one thread while another waits.
const Job = struct {
    module: []const u8,
    compiler: []const u8,
    file: []const u8,
    state: std.atomic.Value(enum(u8) { busy, done, failed }) = .init(.busy),
    /// Whoever leaves last frees it.
    users: std.atomic.Value(u8) = .init(2),

    fn leave(j: *Job) void {
        if (j.users.fetchSub(1, .acq_rel) != 1) return;
        for ([_][]const u8{ j.module, j.compiler, j.file }) |s| gpa.free(s);
        gpa.destroy(j);
    }

    fn run(j: *Job) void {
        defer j.leave();
        j.make() catch |err| {
            std.log.debug("not compiled: {t}", .{err});
            return j.state.store(.failed, .release);
        };
        j.state.store(.done, .release);
    }

    fn make(j: *Job) !void {
        var p: child.Child = try .start(gpa, &.{"vp-compile"}, .{ .bare = true, .silent = true, .file = j.compiler });
        const code = made: {
            errdefer p.kill();
            child.quiet();
            // It reads all of it before it writes.
            try child.writeAll(p.in, j.module);
            p.finish();
            break :made try child.readRest(gpa, p.out, MOST, null);
        };
        defer gpa.free(code);
        if (p.wait() != 0 or code.len == 0) return error.Failed;
        var threaded: std.Io.Threaded = .init_single_threaded;
        try cache.keep(threaded.io(), j.file, code, KEPT);
    }
};

/// The file with the code of `module`, or null if it has to run without. If
/// there is none yet this makes one, for as long as `patience` in milliseconds;
/// after that it is for the next time. `program` is the path of `vp-module`,
/// and the compiler lies beside it. The caller frees it.
pub fn of(program: []const u8, module: []const u8, patience: u32, stopped: *const std.atomic.Value(bool)) !?[]const u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const compiler = try std.fmt.allocPrintSentinel(a, "{s}/vp-compile", .{std.fs.path.dirname(program) orelse "."}, 0);
    var threaded: std.Io.Threaded = .init_single_threaded;
    // Another build of it may be another version.
    const about = std.Io.Dir.cwd().statFile(threaded.io(), compiler, .{}) catch return null;
    var hash: [32]u8 = undefined;
    var h: std.crypto.hash.Blake3 = .init(.{});
    h.update(std.mem.asBytes(&about.size));
    h.update(std.mem.asBytes(&about.mtime.nanoseconds));
    h.update(module);
    h.final(&hash);
    const file = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ try cache.folder(a, "code"), &std.fmt.bytesToHex(hash, .lower) }, 0);
    // Now is when it was last used.
    if (c.utimensat(c.AT.FDCWD, file, null, 0) == 0) return try gpa.dupe(u8, file);

    const j = try gpa.create(Job);
    errdefer gpa.destroy(j);
    j.* = .{ .module = try gpa.dupe(u8, module), .compiler = undefined, .file = undefined };
    errdefer gpa.free(j.module);
    j.compiler = try gpa.dupe(u8, compiler);
    errdefer gpa.free(j.compiler);
    j.file = try gpa.dupe(u8, file);
    errdefer gpa.free(j.file);
    (try std.Thread.spawn(.{}, Job.run, .{j})).detach();
    defer j.leave();
    var waited: u32 = 0;
    while (waited < patience and !stopped.load(.acquire)) : (waited += 2) switch (j.state.load(.acquire)) {
        .busy => _ = c.poll(@constCast(&[_]c.pollfd{}), 0, 2),
        .done => return try gpa.dupe(u8, file),
        .failed => return null,
    };
    return null;
}

/// It is of no use here, such as when it was made for another processor.
pub fn discard(file: []const u8) void {
    const path = gpa.dupeZ(u8, file) catch return;
    defer gpa.free(path);
    _ = c.unlink(path);
}
