//! Answers what an app asks for, by what the user gave it. Each want has a
//! thread of its own, so a slow server does not hold up a file. What it gets
//! can change at any time, and counts from the next request on.
const std = @import("std");
const c = std.c;
const Allocator = std.mem.Allocator;
const package = @import("package.zig");
const grants = @import("grants.zig");
const net = @import("net.zig");
const folder = @import("folder.zig");
const Folder = folder.Folder;
const Camera = @import("camera.zig").Camera;
const Talk = @import("talk.zig").Talk;
const Content = @import("content.zig").Content;
const Poke = @import("poke.zig").Poke;
const Mutex = @import("guests.zig").Mutex;
const Provider = grants.Provider;
const gpa = std.heap.c_allocator;

/// Requests of one want that wait.
const MANY = 64;
/// A camera that nobody asks for pictures is switched off.
const IDLE = 1500;
/// Of a file, at once.
const MOST_READ = 16 << 20;

pub const Broker = struct {
    workers: []*Worker,
    /// A module's requests are answered with these. Called from any thread.
    ctx: *anyopaque,
    answer: *const fn (ctx: *anyopaque, id: u32, data: []const u8) void,
    /// When a camera goes on or off, or something is refused.
    poke: Poke,
    set_up: Setup,

    /// All of it outlives the broker.
    pub const Setup = struct {
        wants: []const package.Want,
        /// Where the app came from, and the folder that is its own.
        from: []const u8 = "",
        own: []const u8 = "",
        /// What the user wrote after its name.
        args: []const []const u8 = &.{},
        /// The file that it is to show.
        content: ?*const Content = null,
        /// To the program that offered it. The first want of that kind has it.
        offered: ?*Talk = null,
    };

    pub fn create(s: Setup, poke: Poke, ctx: *anyopaque, answer: *const fn (*anyopaque, u32, []const u8) void) !*Broker {
        const b = try gpa.create(Broker);
        errdefer gpa.destroy(b);
        b.* = .{ .workers = try gpa.alloc(*Worker, s.wants.len), .ctx = ctx, .answer = answer, .poke = poke, .set_up = s };
        var made: usize = 0;
        errdefer {
            for (b.workers[0..made]) |w| w.stop();
            gpa.free(b.workers);
        }
        for (b.workers, s.wants) |*to, *want| {
            to.* = try Worker.start(b, want);
            made += 1;
        }
        return b;
    }

    pub fn destroy(b: *Broker) void {
        for (b.workers) |w| w.stop();
        gpa.free(b.workers);
        gpa.destroy(b);
    }

    pub fn set(b: *Broker, i: usize, p: Provider) !void {
        const w = b.workers[i];
        w.mutex.lock();
        defer w.mutex.unlock();
        if (w.provider.eql(p)) return;
        const arena = &w.arenas[(w.version + 1) % 2];
        _ = arena.reset(.retain_capacity);
        w.next = try p.dupe(arena.allocator());
        w.provider = w.next;
        w.version += 1;
        w.refused = false;
        w.nudge();
    }

    /// The app wanted something of this that it has not got.
    pub fn refused(b: *Broker, i: usize) bool {
        const w = b.workers[i];
        w.mutex.lock();
        defer w.mutex.unlock();
        return w.refused;
    }

    /// A real camera is on.
    pub fn watching(b: *Broker) bool {
        return for (b.workers) |w| {
            if (w.live.load(.acquire)) break true;
        } else false;
    }

    /// A request of the module: the length of the JSON, the JSON, and data.
    pub fn ask(b: *Broker, id: u32, bytes: []const u8) !void {
        if (bytes.len < 4) return error.BadRequest;
        const len = std.mem.readInt(u32, bytes[0..4], .little);
        if (len > bytes.len - 4 or len > 1 << 20) return error.BadRequest;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const Head = struct { want: []const u8, op: []const u8, with: std.json.Value = .null };
        const head = std.json.parseFromSliceLeaky(Head, a, bytes[4..][0..len], .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return error.BadRequest;
        // What it was started with is no secret from it.
        if (head.want.len == 0 and std.mem.eql(u8, head.op, "args")) {
            b.say(id, .{ .args = b.set_up.args }, "");
            arena.deinit();
            return;
        }
        const request: Request = .{ .id = id, .op = head.op, .with = head.with, .data = try a.dupe(u8, bytes[4 + len ..]), .arena = arena };
        const why = for (b.workers) |w| {
            if (!std.mem.eql(u8, w.want.name, head.want)) continue;
            w.mutex.lock();
            defer w.mutex.unlock();
            if (w.queue.items.len >= MANY) break "busy";
            try w.queue.append(gpa, request);
            w.nudge();
            return;
        } else "unknown";
        b.fail(id, why);
        arena.deinit();
    }

    fn fail(b: *Broker, id: u32, why: []const u8) void {
        b.say(id, .{ .@"error" = why }, "");
    }

    fn say(b: *Broker, id: u32, with: anytype, data: []const u8) void {
        const text = std.json.Stringify.valueAlloc(gpa, with, .{}) catch return;
        defer gpa.free(text);
        const all = gpa.alloc(u8, 4 + text.len + data.len) catch return;
        defer gpa.free(all);
        std.mem.writeInt(u32, all[0..4], @intCast(text.len), .little);
        @memcpy(all[4..][0..text.len], text);
        @memcpy(all[4 + text.len ..], data);
        b.answer(b.ctx, id, all);
    }
};

/// Written as "{}".
const Done = struct {};

const Request = struct {
    id: u32,
    op: []const u8,
    with: std.json.Value,
    data: []const u8,
    arena: std.heap.ArenaAllocator,

    fn as(r: *Request, comptime T: type) !T {
        // Nothing at all is the same as nothing in particular.
        const v: std.json.Value = if (r.with == .null or (r.with == .array and r.with.array.items.len == 0)) .{ .object = .empty } else r.with;
        return std.json.parseFromValueLeaky(T, r.arena.allocator(), v, .{ .ignore_unknown_fields = true }) catch error.BadRequest;
    }
};

const Worker = struct {
    broker: *Broker,
    want: *const package.Want,
    thread: std.Thread = undefined,
    mutex: Mutex = .{},
    /// Has something to read when anything below changed.
    pipe: [2]c.fd_t,
    queue: std.ArrayList(Request) = .empty,
    provider: Provider = .none,
    next: Provider = .none,
    version: u32 = 0,
    arenas: [2]std.heap.ArenaAllocator = .{ .init(gpa), .init(gpa) },
    refused: bool = false,
    quit: bool = false,
    live: std.atomic.Value(bool) = .init(false),

    fn start(b: *Broker, want: *const package.Want) !*Worker {
        const w = try gpa.create(Worker);
        errdefer gpa.destroy(w);
        w.* = .{ .broker = b, .want = want, .pipe = undefined };
        if (c.pipe2(&w.pipe, .{ .CLOEXEC = true, .NONBLOCK = true }) != 0) return error.System;
        errdefer for (w.pipe) |fd| {
            _ = c.close(fd);
        };
        w.thread = if (grants.interfaceOf(want) == .program) try .spawn(.{}, talks, .{w}) else try .spawn(.{}, run, .{w});
        return w;
    }

    fn stop(w: *Worker) void {
        w.mutex.lock();
        w.quit = true;
        w.nudge();
        w.mutex.unlock();
        w.thread.join();
        for (w.queue.items) |*r| r.arena.deinit();
        w.queue.deinit(gpa);
        for (&w.arenas) |*a| a.deinit();
        for (w.pipe) |fd| _ = c.close(fd);
        gpa.destroy(w);
    }

    fn nudge(w: *Worker) void {
        _ = c.write(w.pipe[1], "x", 1);
    }

    fn shine(w: *Worker, on: bool) void {
        if (w.live.swap(on, .acq_rel) != on) w.broker.poke.hit();
    }

    fn run(w: *Worker) void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var version: u32 = 0;
        var given: Provider = .none;
        var files: ?Folder = null;
        var temporary: ?[]const u8 = null;
        var camera: Camera = .{ .gpa = gpa };
        defer {
            if (files) |*f| f.close();
            if (temporary) |path| discard(path);
            camera.stop();
        }
        while (true) {
            var buffer: [64]u8 = undefined;
            var fds = [_]c.pollfd{.{ .fd = w.pipe[0], .events = c.POLL.IN, .revents = 0 }};
            w.mutex.lock();
            const waits = w.queue.items.len == 0 and !w.quit and w.version == version;
            w.mutex.unlock();
            if (waits and c.poll(&fds, 1, if (camera.source != null) IDLE else -1) == 0) {
                camera.stop();
                w.shine(false);
            }
            while (c.read(w.pipe[0], &buffer, buffer.len) > 0) {}
            w.mutex.lock();
            if (w.quit) return w.mutex.unlock();
            const changed = w.version != version;
            if (changed) {
                version = w.version;
                _ = arena.reset(.retain_capacity);
                given = w.next.dupe(arena.allocator()) catch .none;
            }
            var request: ?Request = if (w.queue.items.len > 0) w.queue.orderedRemove(0) else null;
            w.mutex.unlock();
            if (changed) {
                if (files) |*f| f.close();
                files = null;
                if (temporary) |path| discard(path);
                temporary = null;
                camera.stop();
                w.shine(false);
            }
            const r = if (request) |*r| r else continue;
            defer r.arena.deinit();
            const result: anyerror!void = switch (grants.interfaceOf(w.want) orelse {
                w.broker.fail(r.id, "unknown");
                continue;
            }) {
                .files => result: {
                    if (given == .none) break :result error.Denied;
                    if (files == null) files = w.open(given, &temporary) catch |err| break :result err;
                    break :result w.onFiles(&files.?, r);
                },
                .camera => w.onCamera(&camera, given, r),
                .net => w.onNet(given, r),
                .content => w.onContent(given, r),
                .program => unreachable,
            };
            result catch |err| {
                if (err == error.Interrupted) {
                    // It is asked again, of whatever is there now.
                    w.mutex.lock();
                    defer w.mutex.unlock();
                    if (!w.quit) if (w.queue.insert(gpa, 0, r.*)) |_| {
                        r.arena = .init(gpa);
                        continue;
                    } else |_| {};
                }
                if (err == error.Denied) w.refuse();
                w.broker.fail(r.id, word(err));
            };
        }
    }

    fn refuse(w: *Worker) void {
        w.mutex.lock();
        const first = !w.refused;
        w.refused = true;
        w.mutex.unlock();
        if (first) w.broker.poke.hit();
    }

    /// For a program: it speaks when it likes, so this also waits for it. A
    /// `hear` is answered with its next message.
    fn talks(w: *Worker) void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const mine = for (w.broker.workers) |other| {
            if (grants.interfaceOf(other.want) == .program) break other == w;
        } else false;
        var version: u32 = 0;
        var given: Provider = .none;
        var command: ?Talk = null;
        defer if (command) |*k| k.close();
        var hearing: ?u32 = null;
        while (true) {
            const talk: ?*Talk = if (command) |*k| k else if (given == .offered and mine) w.broker.set_up.offered else null;
            var fds: [3]c.pollfd = undefined;
            fds[0] = .{ .fd = w.pipe[0], .events = c.POLL.IN, .revents = 0 };
            fds[1..].* = if (talk) |k| k.polls() else @splat(.{ .fd = -1, .events = 0, .revents = 0 });
            w.mutex.lock();
            const waits = w.queue.items.len == 0 and !w.quit and w.version == version;
            w.mutex.unlock();
            if (waits) _ = c.poll(&fds, 3, -1);
            var buffer: [64]u8 = undefined;
            while (c.read(w.pipe[0], &buffer, buffer.len) > 0) {}
            w.mutex.lock();
            if (w.quit) return w.mutex.unlock();
            const changed = w.version != version;
            if (changed) {
                version = w.version;
                _ = arena.reset(.retain_capacity);
                given = w.next.dupe(arena.allocator()) catch .none;
            }
            var request: ?Request = if (!changed and w.queue.items.len > 0) w.queue.orderedRemove(0) else null;
            w.mutex.unlock();
            if (changed) {
                if (command) |*k| k.close();
                command = null;
                if (given == .command) command = Talk.start(given.command) catch null;
                if (hearing) |id| w.broker.fail(id, "ended");
                hearing = null;
                continue;
            }
            defer if (request) |*r| r.arena.deinit();
            const k = talk orelse {
                const r = request orelse continue;
                w.refuse();
                w.broker.fail(r.id, "denied");
                continue;
            };
            k.pump() catch {};
            if (request) |*r| {
                if (std.mem.eql(u8, r.op, "say")) {
                    if (k.say(r.data)) |_| w.broker.say(r.id, Done{}, "") else |err| w.broker.fail(r.id, word(err));
                    k.pump() catch {};
                } else if (std.mem.eql(u8, r.op, "hear")) {
                    // Only one can have the next message.
                    if (hearing != null) w.broker.fail(r.id, "busy") else hearing = r.id;
                } else w.broker.fail(r.id, "bad request");
            }
            const id = hearing orelse continue;
            if (k.next()) |found| {
                const message = found orelse continue;
                w.broker.say(id, Done{}, message);
                k.done(message);
            } else |err| w.broker.fail(id, word(err));
            hearing = null;
        }
    }

    fn open(w: *Worker, p: Provider, temporary: *?[]const u8) !Folder {
        switch (p) {
            .folder => |f| return .open(f.path, f.write),
            .own => {
                try makeAll(w.broker.set_up.own);
                // One for each want, so that they do not meet.
                const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ w.broker.set_up.own, w.want.name });
                defer gpa.free(path);
                try makeAll(path);
                var f: Folder = try .open(path, true);
                f.limit = folder.MOST_ALL;
                return f;
            },
            .temporary => {
                const path = try std.fmt.allocPrintSentinel(gpa, "{s}/vp-XXXXXX", .{if (c.getenv("TMPDIR")) |d| std.mem.trimEnd(u8, std.mem.span(d), "/") else "/tmp"}, 0);
                if (mkdtemp(path) == null) {
                    gpa.free(path);
                    return error.System;
                }
                temporary.* = path;
                var f: Folder = try .open(path, true);
                f.limit = folder.MOST_ALL;
                return f;
            },
            else => return error.Denied,
        }
    }

    fn onFiles(w: *Worker, f: *Folder, r: *Request) !void {
        const a = r.arena.allocator();
        const o = try r.as(struct { path: []const u8 = "", at_end: bool = false });
        const Op = enum { list, read, write, make, remove };
        switch (std.meta.stringToEnum(Op, r.op) orelse return error.BadRequest) {
            .list => w.broker.say(r.id, .{ .entries = try f.list(a, o.path) }, ""),
            .read => w.broker.say(r.id, Done{}, try f.read(a, o.path)),
            .write => {
                try f.put(o.path, r.data, o.at_end);
                w.broker.say(r.id, Done{}, "");
            },
            .make => {
                try f.make(o.path);
                w.broker.say(r.id, Done{}, "");
            },
            .remove => {
                try f.remove(o.path);
                w.broker.say(r.id, Done{}, "");
            },
        }
    }

    fn onContent(w: *Worker, p: Provider, r: *Request) !void {
        const a = r.arena.allocator();
        var other: ?Content = null;
        defer if (other) |*o| o.close();
        const k: *const Content = switch (p) {
            .given => w.broker.set_up.content orelse return error.Denied,
            .file => |path| k: {
                const name = try a.dupeZ(u8, path);
                other = try .file(name, "");
                other.?.kind = @import("kinds.zig").of(name, try other.?.read(a, 0, 64 << 10));
                break :k &other.?;
            },
            else => return error.Denied,
        };
        if (std.mem.eql(u8, r.op, "about")) return w.broker.say(r.id, .{ .name = k.name, .type = k.kind, .size = k.size }, "");
        if (!std.mem.eql(u8, r.op, "read")) return error.BadRequest;
        const o = try r.as(struct { at: u64 = 0, length: u64 = MOST_READ });
        w.broker.say(r.id, Done{}, try k.read(a, o.at, @min(o.length, MOST_READ)));
    }

    fn onCamera(w: *Worker, k: *Camera, p: Provider, r: *Request) !void {
        if (!std.mem.eql(u8, r.op, "frame")) return error.BadRequest;
        const o = try r.as(struct { width: u32 = 640, height: u32 = 480 });
        if (p == .device) w.shine(true);
        errdefer w.shine(false);
        const pixels = try k.frame(p, o.width, o.height, w.pipe[0]);
        w.broker.say(r.id, .{ .width = o.width, .height = o.height }, pixels);
    }

    fn onNet(w: *Worker, p: Provider, r: *Request) !void {
        if (!std.mem.eql(u8, r.op, "fetch")) return error.BadRequest;
        const o = try r.as(net.Request);
        const answer = try net.fetch(r.arena.allocator(), p, w.broker.set_up.from, o, r.data, w.pipe[0]);
        w.broker.say(r.id, .{ .status = answer.status, .type = answer.type, .location = answer.location }, answer.data);
    }
};

extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;

/// What the app hears. Never more than a word: a message could say things
/// about this computer.
fn word(err: anyerror) []const u8 {
    return switch (err) {
        error.Denied => "denied",
        error.Missing => "missing",
        error.Exists => "exists",
        error.Full => "full",
        error.TooLarge => "too large",
        error.BadRequest, error.BadPath, error.BadSize => "bad request",
        error.NotAFile => "not a file",
        error.NotAFolder => "not a folder",
        error.NotEmpty => "not empty",
        error.NoHost => "no such server",
        error.Ended => "ended",
        error.Busy => "busy",
        else => "failed",
    };
}

/// With the folders around it, only for this user.
pub fn makeAll(path: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    if (path.len == 0 or path.len >= buffer.len) return error.BadPath;
    var at: usize = 1;
    while (true) : (at += 1) {
        at = std.mem.indexOfScalarPos(u8, path, at, '/') orelse path.len;
        @memcpy(buffer[0..at], path[0..at]);
        buffer[at] = 0;
        if (c.mkdir(@ptrCast(&buffer), 0o700) != 0 and at == path.len and c.errno(-1) != .EXIST) return error.System;
        if (at == path.len) return;
    }
}

/// A temporary folder that was made here, with all in it.
fn discard(path: []const u8) void {
    defer gpa.free(path.ptr[0 .. path.len + 1]);
    var threaded: std.Io.Threaded = .init_single_threaded;
    std.Io.Dir.cwd().deleteTree(threaded.io(), path) catch |err| std.log.warn("{s} is still there: {t}", .{ path, err });
}

const t = std.testing;

const Listener = struct {
    mutex: Mutex = .{},
    got: std.ArrayList(struct { id: u32, text: []const u8 }) = .empty,

    fn hear(ctx: *anyopaque, id: u32, data: []const u8) void {
        const l: *Listener = @ptrCast(@alignCast(ctx));
        l.mutex.lock();
        defer l.mutex.unlock();
        l.got.append(gpa, .{ .id = id, .text = gpa.dupe(u8, data[4..]) catch unreachable }) catch unreachable;
    }

    /// The answer to this one, as JSON and data together.
    fn wait(l: *Listener, id: u32) ![]const u8 {
        for (0..500) |_| {
            l.mutex.lock();
            defer l.mutex.unlock();
            for (l.got.items) |g| if (g.id == id) return g.text;
            l.mutex.unlock();
            defer l.mutex.lock();
            _ = c.poll(@constCast(&[_]c.pollfd{}), 0, 10);
        }
        return error.NoAnswer;
    }
};

fn question(b: *Broker, id: u32, json: []const u8, data: []const u8) !void {
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(t.allocator);
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(json.len), .little);
    try all.appendSlice(t.allocator, &len);
    try all.appendSlice(t.allocator, json);
    try all.appendSlice(t.allocator, data);
    try b.ask(id, all.items);
}

test "an app talks to a program" {
    var poke: [2]c.fd_t = undefined;
    _ = c.pipe2(&poke, .{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (poke) |fd| {
        _ = c.close(fd);
    };
    var l: Listener = .{};
    const wants = [_]package.Want{.{ .name = "shop", .interface = "program" }};
    const b: *Broker = try .create(.{ .wants = &wants }, .{ .pipe = poke[1] }, &l, Listener.hear);
    defer b.destroy();
    try question(b, 1, "{\"want\":\"shop\",\"op\":\"hear\"}", "");
    try t.expectEqualStrings("{\"error\":\"denied\"}", try l.wait(1));
    // One that repeats all it gets.
    try b.set(0, .{ .command = "exec cat" });
    try question(b, 2, "{\"want\":\"shop\",\"op\":\"hear\"}", "");
    try question(b, 3, "{\"want\":\"shop\",\"op\":\"hear\"}", "");
    try t.expectEqualStrings("{\"error\":\"busy\"}", try l.wait(3));
    try question(b, 4, "{\"want\":\"shop\",\"op\":\"say\"}", "hello");
    try t.expectEqualStrings("{}", try l.wait(4));
    try t.expectEqualStrings("{}hello", try l.wait(2));
    const long = try t.allocator.alloc(u8, 3 << 20);
    defer t.allocator.free(long);
    @memset(long, 'x');
    try question(b, 5, "{\"want\":\"shop\",\"op\":\"say\"}", long);
    try question(b, 6, "{\"want\":\"shop\",\"op\":\"hear\"}", "");
    try t.expectEqual(2 + long.len, (try l.wait(6)).len);
    try b.set(0, .{ .command = "exit 0" });
    try question(b, 7, "{\"want\":\"shop\",\"op\":\"hear\"}", "");
    try t.expectEqualStrings("{\"error\":\"ended\"}", try l.wait(7));
}

test "the user changes what is behind a name while the app runs" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "mine", .data = "of the user" });
    var buffer: [4096]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(t.io, &buffer)];
    const own = try std.fmt.allocPrint(t.allocator, "{s}/apps/x", .{base});
    defer t.allocator.free(own);
    var poke: [2]c.fd_t = undefined;
    _ = c.pipe2(&poke, .{ .CLOEXEC = true, .NONBLOCK = true });
    defer for (poke) |fd| {
        _ = c.close(fd);
    };
    var l: Listener = .{};
    const wants = [_]package.Want{ .{ .name = "notes", .interface = "files" }, .{ .name = "me", .interface = "camera" }, .{ .name = "odd", .interface = "teleport" } };
    const b: *Broker = try .create(.{ .wants = &wants, .own = own }, .{ .pipe = poke[1] }, &l, Listener.hear);
    defer b.destroy();
    try question(b, 1, "{\"want\":\"notes\",\"op\":\"list\"}", "");
    try t.expectEqualStrings("{\"error\":\"denied\"}", try l.wait(1));
    try t.expect(b.refused(0) and !b.refused(1));

    try b.set(0, .own);
    try question(b, 2, "{\"want\":\"notes\",\"op\":\"write\",\"with\":{\"path\":\"a\"}}", "one");
    try question(b, 3, "{\"want\":\"notes\",\"op\":\"read\",\"with\":{\"path\":\"a\"}}", "");
    try t.expectEqualStrings("{}one", try l.wait(3));
    try t.expectEqualStrings("one", try tmp.dir.readFileAlloc(t.io, "apps/x/notes/a", std.heap.page_allocator, .unlimited));
    try b.set(0, .{ .folder = .{ .path = base } });
    try question(b, 4, "{\"want\":\"notes\",\"op\":\"read\",\"with\":{\"path\":\"mine\"}}", "");
    try t.expectEqualStrings("{}of the user", try l.wait(4));
    try question(b, 5, "{\"want\":\"notes\",\"op\":\"remove\",\"with\":{\"path\":\"mine\"}}", "");
    try t.expectEqualStrings("{\"error\":\"denied\"}", try l.wait(5));

    // One request waits for a camera that never answers, until it is another.
    try b.set(1, .{ .command = "exec sleep 60" });
    try question(b, 6, "{\"want\":\"me\",\"op\":\"frame\",\"with\":{\"width\":1,\"height\":1}}", "");
    _ = c.poll(@constCast(&[_]c.pollfd{}), 0, 50);
    try b.set(1, .{ .color = .{ 'r', 'g', 'b' } });
    try t.expectEqualStrings("{\"width\":1,\"height\":1}rgb\xff", try l.wait(6));

    try question(b, 7, "{\"want\":\"odd\",\"op\":\"go\"}", "");
    try t.expectEqualStrings("{\"error\":\"unknown\"}", try l.wait(7));
    try question(b, 8, "{\"want\":\"other\",\"op\":\"go\"}", "");
    try t.expectEqualStrings("{\"error\":\"unknown\"}", try l.wait(8));
    try question(b, 9, "{\"want\":\"notes\",\"op\":\"format\"}", "");
    try t.expectEqualStrings("{\"error\":\"bad request\"}", try l.wait(9));
    try t.expectError(error.BadRequest, b.ask(10, "\xff\xff\xff\xff{}"));
}
