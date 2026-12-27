//! A program in a pseudo-terminal. Threads of its own read and write, so the
//! window never waits for the program, nor the program for a slow window.
const std = @import("std");
const c = std.c;
const allocator = std.heap.c_allocator;
const linux = @import("builtin").os.tag == .linux;

extern "c" fn forkpty(master: *c.fd_t, name: ?[*:0]u8, termios: ?*const anyopaque, size: ?*const std.posix.winsize) c.pid_t;
extern "c" fn close_range(first: c_uint, last: c_uint, flags: c_int) c_int;
extern "c" fn ioctl(fd: c.fd_t, request: c_ulong, ...) c_int;
extern "c" fn ttyname_r(fd: c_int, buffer: [*]u8, len: usize) c_int;
extern "c" var environ: [*:null]?[*:0]u8;

/// The start of a variable that is only for this program.
pub var unsaid: ?[]const u8 = null;

/// More output than this waits in the program.
const MOST = 1 << 20;
const LOW = 256 << 10;

pub const Pty = struct {
    shared: *Shared,

    pub const Options = struct {
        /// Where it starts. By default where this program is.
        folder: ?[]const u8 = null,
        /// "NAME=value", besides the environment of this program.
        env: []const []const u8 = &.{},
    };

    pub const Size = struct { cols: u16, rows: u16, width: u16 = 0, height: u16 = 0 };

    /// `wake` is called from another thread when there is something to `take`.
    pub fn start(argv: []const []const u8, o: Options, size: Size, wake: *const fn () callconv(.c) void) !Pty {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // All memory is ready before the fork. After it only plain calls are safe.
        const args = try a.allocSentinel(?[*:0]const u8, argv.len, null);
        for (args, argv) |*to, from| to.* = try a.dupeZ(u8, from);
        const file = try find(a, argv[0]);
        const begin: ?[*:0]const u8 = if (o.folder) |f| try a.dupeZ(u8, f) else null;
        const env = try environment(a, o);
        // Which terminal this is, as programs that can show data want to know.
        const signal = "VIEWPORT_TTY=";
        const tty = try a.allocSentinel(u8, signal.len + 128, 0);
        @memcpy(tty[0..signal.len], signal);
        @memset(tty[signal.len..], 0);
        env[env.len - 1] = tty.ptr;

        const s = try allocator.create(Shared);
        errdefer allocator.destroy(s);
        s.* = .{ .wake = wake };
        if (c.pipe(&s.nudge) != 0) return error.NoPipe;
        errdefer for (s.nudge) |fd| {
            _ = c.close(fd);
        };
        const w = winsize(size);
        s.pid = forkpty(&s.master, null, null, &w);
        if (s.pid < 0) return error.NoTerminal;
        if (s.pid == 0) {
            // Whatever this program or its libraries have open is not for others.
            if (linux) _ = close_range(3, std.math.maxInt(c_uint), 0) else {
                var fd: c.fd_t = 3;
                while (fd < 1024) : (fd += 1) _ = c.close(fd);
            }
            // It may be gone by now. Then this one has to do.
            if (begin) |f| _ = c.chdir(f);
            _ = ttyname_r(0, tty.ptr + signal.len, 128);
            _ = c.execve(file, args, env);
            const problem = "vp: this program cannot be run\r\n";
            _ = c.write(2, problem, problem.len);
            c._exit(127);
        }
        errdefer _ = c.kill(s.pid, .HUP);
        errdefer _ = c.close(s.master);
        for ([_]c.fd_t{ s.master, s.nudge[0], s.nudge[1] }) |fd| {
            _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
            _ = c.fcntl(fd, c.F.SETFL, c.fcntl(fd, c.F.GETFL) | @as(c_int, @bitCast(c.O{ .NONBLOCK = true })));
        }
        s.refs = .init(3);
        (std.Thread.spawn(.{}, Shared.wait, .{s}) catch |err| {
            s.refs = .init(1);
            return err;
        }).detach();
        // The one above is running by now, so this one cannot just be undone.
        if (std.Thread.spawn(.{}, Shared.run, .{s})) |thread| thread.detach() else |_| {
            s.lock();
            s.ended = true;
            s.unlock();
            s.drop();
        }
        return .{ .shared = s };
    }

    /// Hangs up, as when a terminal's window is closed.
    pub fn stop(p: Pty) void {
        const s = p.shared;
        s.lock();
        s.quit = true;
        if (!s.exited) _ = c.kill(s.pid, .HUP);
        s.unlock();
        s.poke();
        s.drop();
    }

    /// What the program wrote since the last time. The caller frees it.
    pub fn take(p: Pty) []u8 {
        const s = p.shared;
        s.lock();
        s.waking = false;
        var got = s.in;
        s.in = .empty;
        s.unlock();
        if (got.items.len >= MOST) s.poke();
        return got.toOwnedSlice(allocator) catch &.{};
    }

    pub fn free(_: Pty, data: []u8) void {
        allocator.free(data);
    }

    pub fn write(p: Pty, data: []const u8) void {
        const s = p.shared;
        s.lock();
        if (!s.ended) s.out.appendSlice(allocator, data) catch {};
        s.unlock();
        s.poke();
    }

    /// How much of that the program has not taken yet.
    pub fn backlog(p: Pty) usize {
        p.shared.lock();
        defer p.shared.unlock();
        return p.shared.out.items.len;
    }

    pub fn resize(p: Pty, size: Size) void {
        const w = winsize(size);
        _ = ioctl(p.shared.master, if (linux) 0x5414 else 0x80087467, &w);
    }

    /// The process that has the terminal now, if it is not the one that was
    /// started: what the user runs in a shell.
    pub fn guest(p: Pty) ?c.pid_t {
        const group = p.front() orelse return null;
        return if (group != p.shared.pid) group else null;
    }

    /// The process group that has the terminal.
    pub fn front(p: Pty) ?c.pid_t {
        const s = p.shared;
        s.lock();
        defer s.unlock();
        if (s.exited) return null;
        const group = tcgetpgrp(s.master);
        return if (group > 0) group else null;
    }

    /// The folder of that process, or else of the one that was started. Only
    /// Linux tells.
    pub fn folder(p: Pty, a: std.mem.Allocator) ?[]const u8 {
        if (!linux) return null;
        const group = p.front() orelse return null;
        const link = std.fmt.allocPrintSentinel(a, "/proc/{d}/cwd", .{group}, 0) catch return null;
        const out = a.alloc(u8, 4096) catch return null;
        const n = c.readlink(link, out.ptr, out.len);
        return if (n > 0 and n < out.len and out[0] == '/') out[0..@intCast(n)] else null;
    }

    /// The name of the process that has the terminal.
    pub fn name(p: Pty, a: std.mem.Allocator) ?[]const u8 {
        if (!linux) return null;
        const group = p.front() orelse return null;
        const file = std.fmt.allocPrintSentinel(a, "/proc/{d}/comm", .{group}, 0) catch return null;
        const fd = c.open(file, .{ .CLOEXEC = true });
        if (fd < 0) return null;
        defer _ = c.close(fd);
        const out = a.alloc(u8, 64) catch return null;
        const n = c.read(fd, out.ptr, out.len);
        if (n <= 0) return null;
        const text = std.mem.trimEnd(u8, out[0..@intCast(n)], "\n");
        return if (text.len > 0 and std.unicode.utf8ValidateSlice(text)) text else null;
    }

    /// The program is gone, and everything it wrote was taken.
    pub fn over(p: Pty) bool {
        const s = p.shared;
        s.lock();
        defer s.unlock();
        return s.ended and s.in.items.len == 0;
    }

    fn winsize(size: Size) std.posix.winsize {
        return .{ .col = size.cols, .row = size.rows, .xpixel = size.width, .ypixel = size.height };
    }

    fn find(a: std.mem.Allocator, program: []const u8) ![*:0]const u8 {
        if (std.mem.indexOfScalar(u8, program, '/') != null) return try a.dupeZ(u8, program);
        const path: []const u8 = if (c.getenv("PATH")) |p| std.mem.span(p) else "/usr/bin:/bin";
        var dirs = std.mem.splitScalar(u8, path, ':');
        while (dirs.next()) |dir| {
            const whole = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ if (dir.len > 0) dir else ".", program }, 0);
            if (c.access(whole, c.X_OK) == 0) return whole;
        }
        return error.ProgramNotFound;
    }

    fn environment(a: std.mem.Allocator, o: Options) ![:null]?[*:0]const u8 {
        var list: std.ArrayList(?[*:0]const u8) = .empty;
        var i: usize = 0;
        const ours = [_][]const u8{ "TERM=", "COLORTERM=", "TERM_PROGRAM=", "TERM_PROGRAM_VERSION=", "WINDOWID=", "VIEWPORT_TTY=", "VIEWPORT=", "LINES=", "COLUMNS=", "TZ=" };
        while (environ[i]) |entry| : (i += 1) {
            const text = std.mem.span(entry);
            if (unsaid) |start_of| if (std.mem.startsWith(u8, text, start_of)) continue;
            const replaced = for (ours) |start_of| {
                if (std.mem.startsWith(u8, text, start_of)) break true;
            } else for (o.env) |new| {
                if (std.mem.startsWith(u8, text, new[0 .. std.mem.indexOfScalar(u8, new, '=').? + 1])) break true;
            } else o.folder != null and std.mem.startsWith(u8, text, "PWD=");
            if (!replaced) try list.append(a, entry);
        }
        for (o.env) |new| try list.append(a, try a.dupeZ(u8, new));
        // The one of the settings is for what the terminal shows.
        if (@import("viewport").local_time.before) |zone| try list.append(a, try std.fmt.allocPrintSentinel(a, "TZ={s}", .{zone}, 0));
        // What most systems have a description of.
        try list.append(a, "TERM=xterm-256color");
        try list.append(a, "COLORTERM=truecolor");
        try list.append(a, "TERM_PROGRAM=viewport");
        // Its value comes later.
        try list.append(a, "VIEWPORT_TTY=");
        return list.toOwnedSliceSentinel(a, null);
    }
};

/// Used by the window and both threads. The last one frees it.
const Shared = struct {
    mutex: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,
    refs: std.atomic.Value(u32) = .init(1),
    pid: c.pid_t = 0,
    master: c.fd_t = -1,
    /// Interrupts `poll`.
    nudge: [2]c.fd_t = .{ -1, -1 },
    in: std.ArrayList(u8) = .empty,
    out: std.ArrayList(u8) = .empty,
    /// Nothing more will come.
    ended: bool = false,
    /// The process is gone, and its number may belong to another one.
    exited: bool = false,
    quit: bool = false,
    /// The window knows that there is something.
    waking: bool = false,
    wake: *const fn () callconv(.c) void,

    fn lock(s: *Shared) void {
        _ = c.pthread_mutex_lock(&s.mutex);
    }

    fn unlock(s: *Shared) void {
        _ = c.pthread_mutex_unlock(&s.mutex);
    }

    fn drop(s: *Shared) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        for ([_]c.fd_t{ s.master, s.nudge[0], s.nudge[1] }) |fd| _ = c.close(fd);
        s.in.deinit(allocator);
        s.out.deinit(allocator);
        allocator.destroy(s);
    }

    fn poke(s: *Shared) void {
        _ = c.write(s.nudge[1], "x", 1);
    }

    fn tell(s: *Shared) void {
        s.lock();
        const call = !s.waking and !s.quit;
        s.waking = true;
        s.unlock();
        if (call) s.wake();
    }

    fn wait(s: *Shared) void {
        defer s.drop();
        // Without collecting it yet, so that its number stays its own.
        var info: [128]u8 align(16) = undefined;
        while (waitid(1, s.pid, &info, 4 | 0x01000000) != 0) {
            if (c._errno().* != @intFromEnum(c.E.INTR)) break;
        }
        s.lock();
        s.exited = true;
        s.unlock();
        _ = c.waitpid(s.pid, null, 0);
        s.poke();
    }

    fn run(s: *Shared) void {
        defer s.drop();
        var buffer: [64 << 10]u8 = undefined;
        while (true) {
            s.lock();
            const full = s.in.items.len >= MOST;
            const writes = s.out.items.len > 0;
            const exited = s.exited;
            const quit = s.quit;
            s.unlock();
            if (quit) return;
            var fds = [_]c.pollfd{
                .{ .fd = s.master, .events = (if (full) 0 else @as(c_short, c.POLL.IN)) | (if (writes) @as(c_short, c.POLL.OUT) else 0), .revents = 0 },
                .{ .fd = s.nudge[0], .events = c.POLL.IN, .revents = 0 },
            };
            // Programs that it left behind may hold the terminal open.
            if (c.poll(&fds, fds.len, if (exited) 50 else -1) == 0 and exited and !full) break;
            if (fds[1].revents != 0) _ = c.read(s.nudge[0], &buffer, buffer.len);
            if (fds[0].revents & c.POLL.OUT != 0) {
                s.lock();
                const n = c.write(s.master, s.out.items.ptr, @min(s.out.items.len, 4096));
                const before = s.out.items.len;
                if (n > 0) s.out.replaceRangeAssumeCapacity(0, @intCast(n), "");
                // There may be more for it that waits elsewhere.
                const low = before > LOW and s.out.items.len <= LOW;
                s.unlock();
                if (low) s.tell();
            }
            if (!full and fds[0].revents & (c.POLL.IN | c.POLL.HUP | c.POLL.ERR) != 0) {
                const n = c.read(s.master, &buffer, buffer.len);
                if (n > 0) {
                    s.lock();
                    s.in.appendSlice(allocator, buffer[0..@intCast(n)]) catch {};
                    s.unlock();
                    s.tell();
                } else if (n == 0 or (c._errno().* != @intFromEnum(c.E.AGAIN) and c._errno().* != @intFromEnum(c.E.INTR))) break;
            }
        }
        s.lock();
        s.ended = true;
        s.waking = false;
        s.unlock();
        s.tell();
    }
};

extern "c" fn tcgetpgrp(fd: c.fd_t) c.pid_t;
extern "c" fn waitid(kind: c_int, id: c.pid_t, info: *anyopaque, options: c_int) c_int;
