//! Apps with an interface of their own, in place of the lines of a terminal.
//! Programs find the socket of their terminal in `VIEWPORT`. Whatever connects
//! there is shown until it disconnects. Threads read and write, so the window
//! never waits for an app.
const std = @import("std");
const vp = @import("viewport");
const c = std.c;
const transport = vp.transport;
const gpa = std.heap.c_allocator;
const Wake = *const fn () callconv(.c) void;

/// More than this waits in the app.
const MOST = 16 << 20;
/// Of one terminal at a time. More are turned away.
const MANY = 8;

extern "c" fn getuid() c.uid_t;

pub const Guest = struct {
    id: u64,
    source: vp.proxy.Source,
    link: *Link,

    pub fn create(id: u64, link: *Link) !*Guest {
        const g = try gpa.create(Guest);
        errdefer gpa.destroy(g);
        g.* = .{ .id = id, .source = try .init(gpa), .link = link };
        return g;
    }

    /// After `Proxy.forget`.
    pub fn destroy(g: *Guest) void {
        g.link.close();
        g.source.deinit();
        gpa.destroy(g);
    }

    /// Take what the app sent. False once it is gone, or did what it may not.
    pub fn read(g: *Guest) bool {
        var over = false;
        var messages = g.link.take(&over);
        defer messages.deinit(gpa);
        var failed: ?anyerror = null;
        for (messages.items) |m| {
            defer gpa.free(m.payload);
            if (failed == null) g.source.receive(m.header, m.payload) catch |err| {
                failed = err;
            };
        }
        if (failed) |err| std.log.warn("an app was disconnected: {t}", .{err});
        return !over and failed == null;
    }

    pub fn write(g: *Guest) void {
        const out = &g.source.out;
        if (out.items.len > 0) g.link.send(out.items);
        out.clearRetainingCapacity();
    }

    /// There is something to see.
    pub fn ready(g: *const Guest) bool {
        return g.source.mirror.tree.root != null;
    }
};

/// Where the programs of one terminal can connect.
pub const Door = struct {
    shared: *Shared,

    const Shared = struct {
        mutex: Mutex = .{},
        refs: std.atomic.Value(u32) = .init(2),
        listener: transport.Listener,
        path: [:0]const u8,
        links: std.ArrayList(*Link) = .empty,
        closed: bool = false,
        wake: Wake,

        fn drop(s: *Shared) void {
            if (s.refs.fetchSub(1, .acq_rel) != 1) return;
            for (s.links.items) |l| l.close();
            s.links.deinit(gpa);
            s.listener.close();
            gpa.free(s.path);
            gpa.destroy(s);
        }

        fn run(s: *Shared) void {
            defer s.drop();
            while (true) {
                const conn = s.listener.accept() catch return;
                s.mutex.lock();
                defer s.mutex.unlock();
                if (s.closed) {
                    _ = c.close(conn.fd);
                    return;
                }
                s.links.ensureUnusedCapacity(gpa, 1) catch {
                    _ = c.close(conn.fd);
                    continue;
                };
                if (s.links.items.len >= MANY) {
                    _ = c.close(conn.fd);
                    continue;
                }
                s.links.appendAssumeCapacity(Link.create(conn, s.wake) catch continue);
                s.wake();
            }
        }
    };

    pub fn open(id: u64, wake: Wake) !Door {
        const dir = try folder();
        defer gpa.free(dir);
        const path = try std.fmt.allocPrintSentinel(gpa, "{s}/{d}-{d}.sock", .{ dir, c.getpid(), id }, 0);
        errdefer gpa.free(path);
        const s = try gpa.create(Shared);
        errdefer gpa.destroy(s);
        s.* = .{ .listener = try .init(path), .path = path, .wake = wake };
        errdefer s.listener.close();
        (try std.Thread.spawn(.{}, Shared.run, .{s})).detach();
        return .{ .shared = s };
    }

    /// The value of `VIEWPORT` for its programs.
    pub fn address(d: Door, a: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "VIEWPORT=unix://{s}", .{d.shared.path});
    }

    pub fn close(d: Door) void {
        const s = d.shared;
        _ = c.unlink(s.path);
        s.mutex.lock();
        s.closed = true;
        s.mutex.unlock();
        // Ends `accept`.
        _ = c.shutdown(s.listener.fd, c.SHUT.RDWR);
        s.drop();
    }

    /// Who came since the last time.
    pub fn take(d: Door, a: std.mem.Allocator) ![]*Link {
        d.shared.mutex.lock();
        defer d.shared.mutex.unlock();
        const got = try a.dupe(*Link, d.shared.links.items);
        d.shared.links.clearRetainingCapacity();
        return got;
    }
};

/// Only this user can look into it.
fn folder() ![:0]const u8 {
    const path = if (c.getenv("XDG_RUNTIME_DIR")) |d|
        try std.fmt.allocPrintSentinel(gpa, "{s}/viewport", .{std.mem.span(d)}, 0)
    else
        try std.fmt.allocPrintSentinel(gpa, "{s}/viewport-{d}", .{ if (c.getenv("TMPDIR")) |d| std.mem.trimEnd(u8, std.mem.span(d), "/") else "/tmp", getuid() }, 0);
    errdefer gpa.free(path);
    if (c.mkdir(path, 0o700) != 0 and c.errno(-1) != .EXIST) return error.NoFolder;
    // Someone else may have made it first.
    const fd = c.open(path, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true });
    if (fd < 0) return error.NoFolder;
    defer _ = c.close(fd);
    // Fails unless it belongs to this user.
    if (c.fchmod(fd, 0o700) != 0) return error.NoFolder;
    return path;
}

/// Remove the sockets of terminals that ended without doing so.
pub fn sweep(io: std.Io) void {
    const path = folder() catch return;
    defer gpa.free(path);
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return) |e| {
        if (!std.mem.endsWith(u8, e.name, ".sock")) continue;
        const end = std.mem.indexOfScalar(u8, e.name, '-') orelse continue;
        const pid = std.fmt.parseInt(c.pid_t, e.name[0..end], 10) catch continue;
        if (pid <= 0 or c.kill(pid, @enumFromInt(0)) == 0 or c.errno(-1) != .SRCH) continue;
        dir.deleteFile(io, e.name) catch {};
    }
}

/// A connection, used by the window and two threads. The last one closes it.
pub const Link = struct {
    mutex: Mutex = .{},
    changed: c.pthread_cond_t = c.PTHREAD_COND_INITIALIZER,
    refs: std.atomic.Value(u32) = .init(3),
    conn: transport.Conn,
    in: std.ArrayList(transport.Message) = .empty,
    size: usize = 0,
    out: std.ArrayList(u8) = .empty,
    ended: bool = false,
    quit: bool = false,
    waking: bool = false,
    wake: Wake,

    /// Closes `conn` if it fails.
    fn create(conn: transport.Conn, wake: Wake) !*Link {
        const l = gpa.create(Link) catch |err| {
            _ = c.close(conn.fd);
            return err;
        };
        l.* = .{ .conn = conn, .wake = wake };
        var started: u32 = 0;
        inline for (.{ reads, writes }) |work| if (std.Thread.spawn(.{}, work, .{l})) |thread| {
            thread.detach();
            started += 1;
        } else |_| {};
        if (started == 2) return l;
        for (0..2 - started) |_| l.drop();
        l.close();
        return error.NoThread;
    }

    fn drop(l: *Link) void {
        if (l.refs.fetchSub(1, .acq_rel) != 1) return;
        l.conn.close();
        for (l.in.items) |m| gpa.free(m.payload);
        l.in.deinit(gpa);
        l.out.deinit(gpa);
        gpa.destroy(l);
    }

    pub fn close(l: *Link) void {
        l.mutex.lock();
        l.quit = true;
        l.mutex.unlock();
        _ = c.pthread_cond_broadcast(&l.changed);
        _ = c.shutdown(l.conn.fd, c.SHUT.RDWR);
        l.drop();
    }

    fn take(l: *Link, over: *bool) std.ArrayList(transport.Message) {
        l.mutex.lock();
        defer l.mutex.unlock();
        const got = l.in;
        over.* = l.ended;
        l.in = .empty;
        l.size = 0;
        l.waking = false;
        _ = c.pthread_cond_broadcast(&l.changed);
        return got;
    }

    fn send(l: *Link, bytes: []const u8) void {
        l.mutex.lock();
        defer l.mutex.unlock();
        // An app that never reads is of no use.
        if (l.out.items.len > MOST) {
            _ = c.shutdown(l.conn.fd, c.SHUT.RDWR);
            return;
        }
        l.out.appendSlice(gpa, bytes) catch return;
        _ = c.pthread_cond_broadcast(&l.changed);
    }

    fn reads(l: *Link) void {
        defer l.drop();
        while (true) {
            const message = l.conn.receive(gpa) catch null;
            l.mutex.lock();
            if (message) |m| {
                l.in.append(gpa, m) catch {
                    gpa.free(m.payload);
                    l.ended = true;
                };
                l.size += m.payload.len;
            } else l.ended = true;
            const over = l.ended or l.quit;
            const call = !l.waking and !l.quit;
            l.waking = true;
            l.mutex.unlock();
            if (call) l.wake();
            if (over) return;
            l.mutex.lock();
            while (l.size > MOST and !l.quit) _ = c.pthread_cond_wait(&l.changed, &l.mutex.value);
            l.mutex.unlock();
        }
    }

    fn writes(l: *Link) void {
        defer l.drop();
        var sending: std.ArrayList(u8) = .empty;
        defer sending.deinit(gpa);
        while (true) {
            l.mutex.lock();
            while (l.out.items.len == 0 and !l.quit and !l.ended) _ = c.pthread_cond_wait(&l.changed, &l.mutex.value);
            const over = l.quit or l.ended;
            std.mem.swap(std.ArrayList(u8), &sending, &l.out);
            l.mutex.unlock();
            if (over) return;
            l.conn.send(sending.items) catch return;
            sending.clearRetainingCapacity();
        }
    }
};

pub const Mutex = struct {
    value: c.pthread_mutex_t = c.PTHREAD_MUTEX_INITIALIZER,

    pub fn lock(m: *Mutex) void {
        _ = c.pthread_mutex_lock(&m.value);
    }

    pub fn unlock(m: *Mutex) void {
        _ = c.pthread_mutex_unlock(&m.value);
    }
};
