//! Other programs, with a pipe on each side.
const std = @import("std");
const c = std.c;
const Allocator = std.mem.Allocator;

extern "c" var environ: [*:null]?[*:0]u8;

pub const Child = struct {
    pid: c.pid_t,
    in: c.fd_t,
    out: c.fd_t,

    pub const Options = struct {
        /// Nothing about this computer or its user.
        bare: bool = false,
        /// Where it complains. By default where this program does.
        silent: bool = false,
        /// What it is called there, if not the first of `argv`.
        file: ?[]const u8 = null,
        /// "NAME=value", besides the environment of this program.
        env: []const []const u8 = &.{},
        /// Where it starts, if not here.
        folder: ?[]const u8 = null,
        /// Gets a pipe with what it complains about.
        err: ?*c.fd_t = null,
    };

    /// From a thread that lives as long as it should.
    pub fn start(gpa: Allocator, argv: []const []const u8, o: Options) !Child {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const file = try find(a, o.file orelse argv[0]);
        const args = try a.allocSentinel(?[*:0]const u8, argv.len, null);
        for (args, argv) |*to, from| to.* = try a.dupeZ(u8, from);
        const nothing = [_:null]?[*:0]const u8{};
        const env: [*:null]const ?[*:0]const u8 = if (o.bare) &nothing else if (o.env.len == 0) @ptrCast(environ) else try withThese(a, o.env);
        const folder: ?[*:0]const u8 = if (o.folder) |f| try a.dupeZ(u8, f) else null;
        var to = try pipe();
        errdefer shut(&to);
        var from = try pipe();
        errdefer shut(&from);
        var err: ?[2]c.fd_t = if (o.err != null) try pipe() else null;
        errdefer if (err) |*e| shut(e);
        const pid = c.fork();
        if (pid < 0) return error.System;
        if (pid == 0) {
            if (c.dup2(to[0], 0) < 0 or c.dup2(from[1], 1) < 0) c._exit(127);
            if (err) |e| _ = c.dup2(e[1], 2);
            if (folder) |f| _ = c.chdir(f);
            if (o.silent) {
                const null_fd = c.open("/dev/null", .{ .ACCMODE = .WRONLY });
                if (null_fd >= 0) _ = c.dup2(null_fd, 2);
            }
            if (@import("builtin").os.tag == .linux) _ = std.os.linux.close_range(3, std.math.maxInt(c.fd_t), .{ .UNSHARE = false, .CLOEXEC = false }) else {
                var fd: c.fd_t = 3;
                while (fd < 1024) : (fd += 1) _ = c.close(fd);
            }
            // It ends with the thread that started it, whatever stops that.
            if (@import("builtin").os.tag == .linux) _ = std.os.linux.prctl(@intFromEnum(std.os.linux.PR.SET_PDEATHSIG), @intFromEnum(std.os.linux.SIG.KILL), 0, 0, 0);
            _ = c.execve(file, args, env);
            c._exit(127);
        }
        _ = c.close(to[0]);
        _ = c.close(from[1]);
        if (err) |e| {
            _ = c.close(e[1]);
            o.err.?.* = e[0];
        }
        return .{ .pid = pid, .in = to[1], .out = from[0] };
    }

    /// No more input.
    pub fn finish(p: *Child) void {
        if (p.in >= 0) _ = c.close(p.in);
        p.in = -1;
    }

    /// Stops it, whatever it is doing.
    pub fn kill(p: *Child) void {
        _ = c.kill(p.pid, .KILL);
        _ = p.wait();
    }

    /// Its result once it ends, or null if something stopped it.
    pub fn wait(p: *Child) ?u8 {
        p.finish();
        _ = c.close(p.out);
        var status: c_int = 0;
        while (c.waitpid(p.pid, &status, 0) < 0 and c.errno(-1) == .INTR) {}
        const s: u32 = @bitCast(status);
        return if (s & 0x7f == 0) @truncate(s >> 8) else null;
    }
};

fn withThese(a: Allocator, new: []const []const u8) ![*:null]const ?[*:0]const u8 {
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    var i: usize = 0;
    while (environ[i]) |old| : (i += 1) {
        const replaced = for (new) |n| {
            if (std.mem.startsWith(u8, std.mem.span(old), n[0 .. std.mem.indexOfScalar(u8, n, '=').? + 1])) break true;
        } else false;
        if (!replaced) try list.append(a, old);
    }
    for (new) |n| try list.append(a, try a.dupeZ(u8, n));
    return try list.toOwnedSliceSentinel(a, null);
}

fn pipe() ![2]c.fd_t {
    var fds: [2]c.fd_t = undefined;
    if (c.pipe2(&fds, .{ .CLOEXEC = true }) != 0) return error.System;
    return fds;
}

fn shut(fds: *[2]c.fd_t) void {
    for (fds) |fd| _ = c.close(fd);
}

fn find(a: Allocator, program: []const u8) ![*:0]const u8 {
    if (std.mem.indexOfScalar(u8, program, '/') != null) {
        const file = try a.dupeZ(u8, program);
        return if (c.access(file, c.X_OK) == 0) file else error.NoProgram;
    }
    var dirs = std.mem.tokenizeScalar(u8, if (c.getenv("PATH")) |p| std.mem.span(p) else "/usr/bin:/bin", ':');
    while (dirs.next()) |dir| {
        const whole = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, program }, 0);
        if (c.access(whole, c.X_OK) == 0) return whole;
    }
    return error.NoProgram;
}

/// Writing to a program that has ended is an error for this thread, and not the
/// end of this program. Programs that it starts from then on inherit that.
pub fn quiet() void {
    var set: c.sigset_t = std.posix.sigemptyset();
    std.posix.sigaddset(&set, .PIPE);
    std.posix.sigprocmask(c.SIG.BLOCK, &set, null);
}

pub fn writeAll(fd: c.fd_t, bytes: []const u8) !void {
    var left = bytes;
    while (left.len > 0) {
        const n = c.write(fd, left.ptr, left.len);
        if (n < 0) switch (c.errno(n)) {
            .INTR => continue,
            .PIPE => return error.Gone,
            else => return error.System,
        };
        left = left[@intCast(n)..];
    }
}

/// False if the other side closed before the first byte.
pub fn readAll(fd: c.fd_t, into: []u8) !bool {
    var at: usize = 0;
    while (at < into.len) {
        const n = c.read(fd, into[at..].ptr, into.len - at);
        if (n < 0) {
            if (c.errno(n) == .INTR) continue;
            return error.System;
        }
        if (n == 0) return if (at == 0) false else error.Truncated;
        at += @intCast(n);
    }
    return true;
}

/// Everything until it closes. More than `most` is an error, and so is
/// something to read in `stopped`.
pub fn readRest(gpa: Allocator, fd: c.fd_t, most: usize, stopped: ?c.fd_t) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    while (true) {
        try out.ensureUnusedCapacity(gpa, 64 << 10);
        if (stopped) |other| {
            var fds = [_]c.pollfd{ .{ .fd = other, .events = c.POLL.IN, .revents = 0 }, .{ .fd = fd, .events = c.POLL.IN, .revents = 0 } };
            if (c.poll(&fds, 2, -1) < 0) continue;
            if (fds[0].revents != 0) return error.Interrupted;
        }
        const room = out.unusedCapacitySlice();
        const n = c.read(fd, room.ptr, room.len);
        if (n < 0) {
            if (c.errno(n) == .INTR) continue;
            return error.System;
        }
        if (n == 0) return out.toOwnedSlice(gpa);
        out.items.len += @intCast(n);
        if (out.items.len > most) return error.TooLarge;
    }
}
