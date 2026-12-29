//! Apps that a program in a pane offers, also over SSH (zig/src/source/offer.zig
//! has the program's side). The package comes in marks among the output, and
//! runs in `vp` like any other, which asks the user. This passes messages
//! on between that and the program.
//!
//! Output alone does nothing: the program first has to repeat a key that it was
//! sent. So a file with such marks in it, shown by `cat`, is only a file.
const std = @import("std");
const vp = @import("viewport");
const c = std.c;
const marks = vp.marks;
const package = @import("package.zig");
const grants = @import("grants.zig");
const broker = @import("broker.zig");
const child = @import("child.zig");
const Mutex = @import("guests.zig").Mutex;
const clock = @import("screen.zig").clock;
const gpa = std.heap.c_allocator;
const Wake = *const fn () callconv(.c) void;

/// After other output, a program that does not say anything for this long is
/// gone. It says something every two seconds.
const SILENCE = 6;
/// More than this waits, for the app or for the program.
const WAITING = 64 << 20;
const BUSY = 1 << 20;
const PART = 36 << 10;
/// Of all packages that are kept.
const KEPT = 256 << 20;

/// What the program printed that matters here.
pub const Said = union(enum) {
    /// Something else, so perhaps it is gone and this is the shell.
    other,
    app: marks.App,

    pub fn deinit(s: Said) void {
        if (s == .app) inline for (.{ "id", "key", "hash", "bytes" }) |name| gpa.free(@field(s.app, name));
    }
};

/// What was said since the last time, in order. Part of the screen.
pub const Heard = struct {
    list: std.ArrayList(Said) = .empty,
    /// Other output matters.
    all: bool = false,

    pub fn mark(h: *Heard, m: marks.App) !void {
        try h.list.ensureUnusedCapacity(gpa, 1);
        var own = m;
        inline for (.{ "id", "key", "hash", "bytes" }) |name| @field(own, name) = try gpa.dupe(u8, @field(m, name));
        h.list.appendAssumeCapacity(.{ .app = own });
    }

    pub fn text(h: *Heard) void {
        if (!h.all or (h.list.items.len > 0 and h.list.getLast() == .other)) return;
        h.list.append(gpa, .other) catch {};
    }

    pub fn deinit(h: *Heard) void {
        for (h.list.items) |s| s.deinit();
        h.list.deinit(gpa);
    }
};

/// What belongs to the pane.
pub const Around = struct {
    /// "VIEWPORT=...", where `vp` finds the pane.
    address: []const u8,
    /// This program.
    vp: []const u8,
    /// The process group that has the terminal.
    group: c.pid_t,
    /// For the program.
    out: *std.ArrayList(u8),
    /// How much of that it has not taken yet.
    backlog: usize,
    wake: Wake,
    io: std.Io,
};

pub const Offer = struct {
    state: enum { none, asked, getting, running } = .none,
    key: [32]u8 = undefined,
    hash: [64]u8 = undefined,
    size: usize = 0,
    file: []const u8 = "",
    got: std.ArrayList(u8) = .empty,
    group: c.pid_t = 0,
    tube: ?*Tube = null,
    /// Since when it is not clear whether the program is still there.
    doubt: ?f64 = null,
    /// To say in the terminal. Owned.
    problem: ?[]const u8 = null,

    pub fn deinit(o: *Offer) void {
        o.forget();
        if (o.problem) |p| gpa.free(p);
    }

    fn forget(o: *Offer) void {
        if (o.tube) |tube| tube.stop();
        gpa.free(o.file);
        o.got.deinit(gpa);
        o.* = .{ .problem = o.problem };
    }

    /// How much of the package is here.
    pub fn percent(o: *const Offer) ?u7 {
        return if (o.state == .getting) @intCast(o.got.items.len * 100 / @max(1, o.size)) else null;
    }

    pub fn hear(o: *Offer, said: []const Said, by: Around) void {
        for (said) |s| switch (s) {
            .other => if (o.state == .running and o.doubt == null) {
                o.doubt = clock();
            },
            .app => |m| o.step(m, by) catch |err| o.fail(by, switch (err) {
                error.NoProgram => "the app cannot be run, since vp is missing",
                error.WrongPackage => "the app did not arrive whole",
                else => "the app cannot be run",
            }),
        };
        if (o.state != .none and o.state != .running and by.group != o.group) o.forget();
        if (o.state != .running) return;
        if (by.group != o.group or (o.doubt != null and clock() - o.doubt.? > SILENCE)) return o.forget();
        o.bring(by) catch o.fail(by, "the app's messages do not fit into memory");
    }

    fn fail(o: *Offer, by: Around, why: []const u8) void {
        if (o.state != .none) by.out.print(gpa, marks.START ++ "over;{s}" ++ marks.STOP, .{&o.key}) catch {};
        o.forget();
        if (o.problem == null) o.problem = gpa.dupe(u8, why) catch null;
    }

    fn step(o: *Offer, m: marks.App, by: Around) !void {
        if (m.op == .offer) {
            const no = marks.START ++ "for;{s};no" ++ marks.STOP;
            // One at a time.
            if (o.state == .running and o.group == by.group) return by.out.print(gpa, no, .{m.id});
            if (m.hash.len != 64 or m.size == 0 or m.size > package.MOST or m.id.len == 0) return by.out.print(gpa, no, .{m.id});
            o.forget();
            o.key = try vp.offer.random();
            for (&o.hash, m.hash) |*to, b| to.* = std.ascii.toLower(b);
            o.size = @intCast(m.size);
            o.group = by.group;
            o.file = try place(o.group, o.hash);
            const has = if (std.Io.Dir.cwd().readFileAlloc(by.io, o.file, gpa, .limited(package.MOST + 1))) |bytes| has: {
                defer gpa.free(bytes);
                break :has o.fits(bytes);
            } else |_| false;
            o.state = if (has) .asked else .getting;
            return by.out.print(gpa, marks.START ++ "for;{s};{s};{s}" ++ marks.STOP, .{ m.id, &o.key, if (has) "have" else "send" });
        }
        if (o.state == .none or !std.mem.eql(u8, m.key, &o.key)) return;
        o.doubt = null;
        switch (m.op) {
            .offer => unreachable,
            .part => if (o.state == .getting) {
                if (o.got.items.len + m.bytes.len > o.size) return error.WrongPackage;
                try o.got.appendSlice(gpa, m.bytes);
            },
            .start => {
                if (o.state == .running) return;
                if (o.state == .getting) {
                    if (!o.fits(o.got.items)) return error.WrongPackage;
                    try keep(by.io, o.file, o.got.items);
                    o.got.clearAndFree(gpa);
                }
                var group: [16]u8 = undefined;
                var argv: std.ArrayList([]const u8) = .empty;
                defer argv.deinit(gpa);
                try argv.appendSlice(gpa, &.{ by.vp, "--offered-by", std.fmt.bufPrint(&group, "{d}", .{o.group}) catch unreachable, o.file });
                // After the file, all of them are for the app.
                var args = std.mem.splitScalar(u8, m.bytes, 0);
                if (m.bytes.len > 0) while (args.next()) |arg| try argv.append(gpa, arg);
                o.tube = try .start(argv.items, by.address, by.wake);
                o.state = .running;
            },
            .say => if (o.tube) |tube| try tube.send(m.bytes),
            .beat => {},
            .end => o.forget(),
        }
    }

    fn fits(o: *const Offer, bytes: []const u8) bool {
        var hash: [32]u8 = undefined;
        std.crypto.hash.Blake3.hash(bytes, &hash, .{});
        return std.mem.eql(u8, &std.fmt.bytesToHex(hash, .lower), &o.hash);
    }

    /// What the app said, for the program.
    fn bring(o: *Offer, by: Around) !void {
        const tube = o.tube.?;
        // A shell would take it for something typed.
        if (o.doubt != null) return;
        while (by.backlog + by.out.items.len < BUSY) {
            var part: [PART]u8 = undefined;
            const n = tube.take(&part);
            if (n == 0) break;
            try by.out.print(gpa, marks.START ++ "to;{s};{b64}" ++ marks.STOP, .{ &o.key, part[0..n] });
        }
        if (!tube.over()) return;
        const said = tube.complaint();
        o.fail(by, said);
        if (said.len == 0) if (o.problem) |p| {
            gpa.free(p);
            o.problem = null;
        };
    }
};

/// Where a package is kept. Another program cannot find out that it is here,
/// since the name depends on the place that it came from.
fn place(group: c.pid_t, hash: [64]u8) ![]const u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const where = try origin(a, group);
    var mixed: [16]u8 = undefined;
    var h: std.crypto.hash.Blake3 = .init(.{});
    h.update(where.words);
    h.update("\n");
    h.update(&hash);
    h.final(&mixed);
    return std.fmt.allocPrint(gpa, "{s}/{s}.wasm", .{ try folder(a), &std.fmt.bytesToHex(mixed, .lower) });
}

fn folder(a: std.mem.Allocator) ![]const u8 {
    const base: []const u8 = if (c.getenv("XDG_CACHE_HOME")) |d| std.mem.span(d) else try grants.absolute(a, "~/.cache");
    return std.fmt.allocPrint(a, "{s}/viewport/offered", .{base});
}

fn keep(io: std.Io, file: []const u8, bytes: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const path = std.fs.path.dirname(file).?;
    try broker.makeAll(path);
    const cwd = std.Io.Dir.cwd();
    const part = try std.fmt.allocPrint(a, "{s}.{d}.part", .{ file, c.getpid() });
    try cwd.writeFile(io, .{ .sub_path = part, .data = bytes });
    try cwd.rename(part, cwd, file, io);
    // The oldest ones make room.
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
        if (sum > KEPT and !std.mem.eql(u8, old.name, std.fs.path.basename(file))) dir.deleteFile(io, old.name) catch {};
    }
}

// ── Where a program is ────────────────────────────────────────────────

pub const Origin = struct {
    /// Part of who the app is: "ssh:user@host:port" or "program:NAME".
    id: []const u8,
    /// For the user, after "from".
    words: []const u8,
    /// Its `ssh`, if there is one.
    ssh: ?c.pid_t = null,
};

/// Of whatever has the terminal. This only looks at the processes, so `id` of
/// one that uses SSH has yet to be asked for (`through`).
pub fn origin(a: std.mem.Allocator, group: c.pid_t) !Origin {
    var ssh: ?c.pid_t = null;
    if (c.opendir("/proc")) |dir| {
        defer _ = c.closedir(dir);
        while (c.readdir(dir)) |e| {
            const pid = std.fmt.parseInt(c.pid_t, std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.name)), 0), 10) catch continue;
            if (ssh != null and pid > ssh.?) continue;
            // Scripts of this name start it, but do not have its arguments.
            if (!std.mem.eql(u8, std.fs.path.basename(programOf(a, pid) orelse continue), "ssh")) continue;
            const stat = read(a, pid, "stat") orelse continue;
            // The name may have anything in it, and ends with the last bracket.
            const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse continue;
            var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
            _ = fields.next();
            _ = fields.next();
            if ((std.fmt.parseInt(c.pid_t, fields.next() orelse continue, 10) catch continue) == group) ssh = pid;
        }
    }
    if (ssh) |pid| {
        const line = read(a, pid, "cmdline") orelse "";
        return .{ .id = "", .words = line, .ssh = pid };
    }
    const name = std.mem.trimEnd(u8, read(a, group, "comm") orelse "?", "\n");
    const clean = package.clean(a, name, 40) catch "?";
    return .{ .id = try std.fmt.allocPrint(a, "program:{s}", .{clean}), .words = try std.fmt.allocPrint(a, "the program {s} in this terminal", .{clean}) };
}

fn programOf(a: std.mem.Allocator, pid: c.pid_t) ?[]const u8 {
    const link = std.fmt.allocPrintSentinel(a, "/proc/{d}/exe", .{pid}, 0) catch return null;
    const out = a.alloc(u8, 4096) catch return null;
    const n = c.readlink(link, out.ptr, out.len);
    return if (n > 0) out[0..@intCast(n)] else null;
}

fn read(a: std.mem.Allocator, pid: c.pid_t, what: []const u8) ?[]const u8 {
    const file = std.fmt.allocPrintSentinel(a, "/proc/{d}/{s}", .{ pid, what }, 0) catch return null;
    const fd = c.open(file, .{ .CLOEXEC = true });
    if (fd < 0) return null;
    defer _ = c.close(fd);
    return child.readRest(a, fd, 1 << 20, null) catch null;
}

/// Where an `ssh` that runs is connected to, by its own arguments and the
/// user's settings. It says so itself, without connecting.
pub fn through(a: std.mem.Allocator, pid: c.pid_t) !Origin {
    const line = read(a, pid, "cmdline") orelse return error.Unknown;
    var argv: std.ArrayList([]const u8) = .empty;
    // The same one, wherever it is.
    try argv.appendSlice(a, &.{ programOf(a, pid) orelse return error.Unknown, "-G" });
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, "\x00"), 0);
    _ = it.next();
    while (it.next()) |arg| try argv.append(a, arg);
    const here = try std.fmt.allocPrint(a, "/proc/{d}/cwd", .{pid});
    var p: child.Child = try .start(gpa, argv.items, .{ .silent = true, .folder = here });
    p.finish();
    const said = child.readRest(a, p.out, 1 << 20, null) catch "";
    if (p.wait() != 0) return error.Unknown;
    return destination(a, said);
}

/// From what `ssh -G` prints.
fn destination(a: std.mem.Allocator, said: []const u8) !Origin {
    var user: []const u8 = "";
    var host: []const u8 = "";
    var port: []const u8 = "22";
    var lines = std.mem.tokenizeScalar(u8, said, '\n');
    while (lines.next()) |line| {
        const cut = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        inline for (.{ .{ "user", &user }, .{ "hostname", &host }, .{ "port", &port } }) |f| if (std.mem.eql(u8, line[0..cut], f[0])) {
            f[1].* = try package.clean(a, line[cut + 1 ..], 200);
        };
    }
    if (user.len == 0 or host.len == 0) return error.Unknown;
    const plain = std.mem.eql(u8, port, "22");
    return .{
        .id = try std.fmt.allocPrint(a, "ssh:{s}@{s}:{s}", .{ user, host, port }),
        .words = try std.fmt.allocPrint(a, "{s}@{s}{s}{s}, over SSH", .{ user, host, if (plain) "" else ":", if (plain) "" else port }),
    };
}

// ── The app's process ─────────────────────────────────────────────────

/// `vp`, and threads that write to it and read from it. The last of the
/// threads and the pane frees this.
const Tube = struct {
    process: child.Child,
    err: c.fd_t,
    mutex: Mutex = .{},
    changed: c.pthread_cond_t = c.PTHREAD_COND_INITIALIZER,
    refs: std.atomic.Value(u32) = .init(3),
    to: std.ArrayList(u8) = .empty,
    from: std.ArrayList(u8) = .empty,
    /// What it complained about.
    said: [512]u8 = undefined,
    said_len: usize = 0,
    ended: bool = false,
    quit: bool = false,
    wake: Wake,

    fn start(argv: []const []const u8, address: []const u8, wake: Wake) !*Tube {
        const tube = try gpa.create(Tube);
        errdefer gpa.destroy(tube);
        var err: c.fd_t = -1;
        tube.* = .{ .process = try .start(gpa, argv, .{ .env = &.{address}, .err = &err }), .err = err, .wake = wake };
        errdefer {
            _ = c.close(tube.err);
            tube.process.kill();
        }
        const writer: std.Thread = try .spawn(.{}, writes, .{tube});
        const reader = std.Thread.spawn(.{}, reads, .{tube}) catch |failed| {
            tube.mutex.lock();
            tube.quit = true;
            tube.mutex.unlock();
            _ = c.pthread_cond_broadcast(&tube.changed);
            writer.join();
            return failed;
        };
        writer.detach();
        reader.detach();
        return tube;
    }

    fn drop(tube: *Tube) void {
        if (tube.refs.fetchSub(1, .acq_rel) != 1) return;
        tube.to.deinit(gpa);
        tube.from.deinit(gpa);
        gpa.destroy(tube);
    }

    /// It gets the time to clean up behind itself.
    fn stop(tube: *Tube) void {
        tube.mutex.lock();
        tube.quit = true;
        if (!tube.ended) _ = c.kill(tube.process.pid, .TERM);
        tube.mutex.unlock();
        _ = c.pthread_cond_broadcast(&tube.changed);
        tube.drop();
    }

    fn send(tube: *Tube, bytes: []const u8) !void {
        tube.mutex.lock();
        defer tube.mutex.unlock();
        if (tube.to.items.len > WAITING) return error.TooMuch;
        try tube.to.appendSlice(gpa, bytes);
        _ = c.pthread_cond_broadcast(&tube.changed);
    }

    fn take(tube: *Tube, into: []u8) usize {
        tube.mutex.lock();
        defer tube.mutex.unlock();
        const n = @min(into.len, tube.from.items.len);
        @memcpy(into[0..n], tube.from.items[0..n]);
        tube.from.replaceRangeAssumeCapacity(0, n, "");
        _ = c.pthread_cond_broadcast(&tube.changed);
        return n;
    }

    fn over(tube: *Tube) bool {
        tube.mutex.lock();
        defer tube.mutex.unlock();
        return tube.ended and tube.from.items.len == 0;
    }

    /// Once it is over.
    fn complaint(tube: *Tube) []const u8 {
        const text = std.mem.trim(u8, tube.said[0..tube.said_len], " \n");
        const line = text[if (std.mem.lastIndexOfScalar(u8, text, '\n')) |at| at + 1 else 0..];
        return if (std.mem.startsWith(u8, line, "vp: ")) line[4..] else "";
    }

    fn reads(tube: *Tube) void {
        defer tube.drop();
        var buffer: [64 << 10]u8 = undefined;
        var fds = [_]c.pollfd{ .{ .fd = tube.process.out, .events = c.POLL.IN, .revents = 0 }, .{ .fd = tube.err, .events = c.POLL.IN, .revents = 0 } };
        while (fds[0].fd >= 0 or fds[1].fd >= 0) {
            if (c.poll(&fds, 2, -1) < 0) continue;
            for (&fds, 0..) |*f, i| if (f.fd >= 0 and f.revents != 0) {
                const n = c.read(f.fd, &buffer, buffer.len);
                if (n < 0 and c.errno(n) == .INTR) continue;
                if (n <= 0) {
                    f.fd = -1;
                    continue;
                }
                const got = buffer[0..@intCast(n)];
                tube.mutex.lock();
                if (i == 1) {
                    // The end of it says why.
                    const len = @min(got.len, tube.said.len);
                    const old = @min(tube.said_len, tube.said.len - len);
                    std.mem.copyForwards(u8, tube.said[0..old], tube.said[tube.said_len - old .. tube.said_len]);
                    @memcpy(tube.said[old..][0..len], got[got.len - len ..]);
                    tube.said_len = old + len;
                } else {
                    while (tube.from.items.len > BUSY and !tube.quit) _ = c.pthread_cond_wait(&tube.changed, &tube.mutex.value);
                    tube.from.appendSlice(gpa, got) catch {};
                }
                const call = i == 0 and !tube.quit;
                tube.mutex.unlock();
                if (call) tube.wake();
            };
        }
        // Without collecting it yet, so that `stop` hits nobody else.
        var info: [128]u8 align(16) = undefined;
        while (waitid(1, tube.process.pid, &info, 4 | 0x01000000) != 0 and c._errno().* == @intFromEnum(c.E.INTR)) {}
        tube.mutex.lock();
        tube.ended = true;
        const call = !tube.quit;
        tube.mutex.unlock();
        _ = c.pthread_cond_broadcast(&tube.changed);
        _ = c.waitpid(tube.process.pid, null, 0);
        _ = c.close(tube.process.out);
        _ = c.close(tube.err);
        if (call) tube.wake();
    }

    fn writes(tube: *Tube) void {
        defer tube.drop();
        defer tube.process.finish();
        var sending: std.ArrayList(u8) = .empty;
        defer sending.deinit(gpa);
        while (true) {
            tube.mutex.lock();
            while (tube.to.items.len == 0 and !tube.quit and !tube.ended) _ = c.pthread_cond_wait(&tube.changed, &tube.mutex.value);
            const last = tube.quit or tube.ended;
            std.mem.swap(std.ArrayList(u8), &sending, &tube.to);
            tube.mutex.unlock();
            if (last) return;
            child.writeAll(tube.process.in, sending.items) catch return;
            sending.clearRetainingCapacity();
        }
    }
};

extern "c" fn waitid(kind: c_int, id: c.pid_t, info: *anyopaque, options: c_int) c_int;

test "where ssh goes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try destination(a, "host box\nuser ada\nhostname box.example\nport 22\naddressfamily any\n");
    try std.testing.expectEqualStrings("ssh:ada@box.example:22", one.id);
    try std.testing.expectEqualStrings("ada@box.example, over SSH", one.words);
    try std.testing.expectEqualStrings("ada@::1:2200, over SSH", (try destination(a, "user ada\nhostname ::1\nport 2200\n")).words);
    try std.testing.expectError(error.Unknown, destination(a, "port 22\n"));
}
