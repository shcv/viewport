//! The process that a module runs in (module/run/src/main.rs). It is locked in,
//! so all that it can do is to send messages here. Two threads read and write,
//! so a module that is busy, or has yet to be compiled, never holds up the
//! shell around it.
const std = @import("std");
const c = std.c;
const child = @import("child.zig");
const code = @import("code.zig");
const Mutex = @import("guests.zig").Mutex;
const Poke = @import("poke.zig").Poke;
const gpa = std.heap.c_allocator;

pub const Kind = enum(u8) { view = 0, ask = 1, end = 2, log = 3, idle = 4, module = 5, code = 6, _ };
pub const Message = struct { kind: Kind, id: u32, data: []u8 };

pub const MOST = 64 << 20;
/// More than this waits, on either side.
const WAITING = 32 << 20;
const HEAD = 9;
/// How long a module waits for its code before it starts without, in
/// milliseconds.
const PATIENCE = 3000;

pub const Engine = struct {
    process: child.Child,
    /// Until it is sent.
    module: []const u8,
    program: []const u8,
    /// The file with its code, if it has one.
    code: ?[]const u8 = null,
    /// When there is something to `take`.
    poke: Poke,
    threads: [2]std.Thread,
    mutex: Mutex = .{},
    changed: c.pthread_cond_t = c.PTHREAD_COND_INITIALIZER,
    in: std.ArrayList(Message) = .empty,
    in_size: usize = 0,
    out: std.ArrayList(u8) = .empty,
    ended: bool = false,
    quit: bool = false,
    /// The same, for who waits for something else.
    stopped: std.atomic.Value(bool) = .init(false),
    /// Whether it runs as code for this computer. Known before its first page.
    compiled: std.atomic.Value(bool) = .init(false),

    /// `program` is the path of `vp-module`.
    pub fn start(program: []const u8, module: []const u8, poke: Poke) !*Engine {
        const e = try gpa.create(Engine);
        errdefer gpa.destroy(e);
        if (module.len > MOST) return error.TooLarge;
        const own = try gpa.dupe(u8, module);
        errdefer gpa.free(own);
        const path = try gpa.dupe(u8, program);
        errdefer gpa.free(path);
        e.* = .{ .process = try .start(gpa, &.{"vp-module"}, .{ .bare = true, .file = program }), .module = own, .program = path, .poke = poke, .threads = undefined };
        errdefer e.process.kill();
        e.threads[0] = try .spawn(.{}, reads, .{e});
        errdefer {
            e.stopping();
            e.threads[0].join();
        }
        e.threads[1] = try .spawn(.{}, writes, .{e});
        return e;
    }

    fn stopping(e: *Engine) void {
        e.mutex.lock();
        e.quit = true;
        e.mutex.unlock();
        e.stopped.store(true, .release);
        _ = c.pthread_cond_broadcast(&e.changed);
        // Both sides of the pipes close with it.
        _ = c.kill(e.process.pid, .KILL);
    }

    pub fn stop(e: *Engine) void {
        e.stopping();
        for (e.threads) |thread| thread.join();
        e.process.kill();
        for (e.in.items) |m| gpa.free(m.data);
        e.in.deinit(gpa);
        e.out.deinit(gpa);
        gpa.free(e.module);
        gpa.free(e.program);
        if (e.code) |file| gpa.free(file);
        gpa.destroy(e);
    }

    /// Never waits. From any thread.
    pub fn send(e: *Engine, kind: Kind, id: u32, data: []const u8) !void {
        if (data.len > MOST) return error.TooLarge;
        e.mutex.lock();
        defer e.mutex.unlock();
        if (e.ended) return;
        if (e.out.items.len > MOST + WAITING) return error.TooLarge;
        try e.out.ensureUnusedCapacity(gpa, HEAD + data.len);
        e.out.appendSliceAssumeCapacity(&head(kind, id, data.len));
        e.out.appendSliceAssumeCapacity(data);
        _ = c.pthread_cond_broadcast(&e.changed);
    }

    /// What came since the last time. The caller frees each and the list. After
    /// an `end` there is nothing more.
    pub fn take(e: *Engine) std.ArrayList(Message) {
        e.mutex.lock();
        defer e.mutex.unlock();
        const got = e.in;
        e.in = .empty;
        e.in_size = 0;
        _ = c.pthread_cond_broadcast(&e.changed);
        return got;
    }

    fn reads(e: *Engine) void {
        while (true) {
            const message: ?Message = receive(e.process.out) catch null;
            if (message) |m| if (m.kind == .code) {
                defer gpa.free(m.data);
                e.compiled.store(m.data.len == 0, .release);
                if (m.data.len > 0) code.discard(e.code.?);
                continue;
            };
            const last = message == null or message.?.kind == .end;
            e.mutex.lock();
            defer e.mutex.unlock();
            while (e.in_size > WAITING and !e.quit) _ = c.pthread_cond_wait(&e.changed, &e.mutex.value);
            // It stopped without a word, as when it did something forbidden.
            const m = message orelse Message{ .kind = .end, .id = 0, .data = &.{} };
            e.in.append(gpa, m) catch {
                gpa.free(m.data);
                return;
            };
            e.in_size += m.data.len;
            e.ended = e.ended or last;
            if (!e.quit) e.poke.hit();
            _ = c.pthread_cond_broadcast(&e.changed);
            if (last or e.quit) return;
        }
    }

    /// What it needs to run. The rest can only follow.
    fn first(e: *Engine) !void {
        e.code = code.of(e.program, e.module, PATIENCE, &e.stopped) catch null;
        if (e.stopped.load(.acquire)) return;
        if (e.code) |file| {
            try child.writeAll(e.process.in, &head(.code, 0, file.len));
            try child.writeAll(e.process.in, file);
        }
        try child.writeAll(e.process.in, &head(.module, 0, e.module.len));
        try child.writeAll(e.process.in, e.module);
    }

    fn writes(e: *Engine) void {
        child.quiet();
        e.first() catch return;
        var sending: std.ArrayList(u8) = .empty;
        defer sending.deinit(gpa);
        while (true) {
            e.mutex.lock();
            while (e.out.items.len == 0 and !e.quit and !e.ended) _ = c.pthread_cond_wait(&e.changed, &e.mutex.value);
            const over = e.quit or e.ended;
            std.mem.swap(std.ArrayList(u8), &sending, &e.out);
            e.mutex.unlock();
            if (over) return;
            child.writeAll(e.process.in, sending.items) catch return;
            sending.clearRetainingCapacity();
        }
    }
};

fn head(kind: Kind, id: u32, size: usize) [HEAD]u8 {
    var out: [HEAD]u8 = undefined;
    std.mem.writeInt(u32, out[0..4], @intCast(size), .little);
    out[4] = @intFromEnum(kind);
    std.mem.writeInt(u32, out[5..9], id, .little);
    return out;
}

fn receive(fd: c.fd_t) !?Message {
    var top: [HEAD]u8 = undefined;
    if (!try child.readAll(fd, &top)) return null;
    const size = std.mem.readInt(u32, top[0..4], .little);
    if (size > MOST) return error.TooLarge;
    const data = try gpa.alloc(u8, size);
    errdefer gpa.free(data);
    if (size > 0 and !try child.readAll(fd, data)) return error.Truncated;
    return .{ .kind = @enumFromInt(top[4]), .id = std.mem.readInt(u32, top[5..9], .little), .data = data };
}

test "with code, with a file that is none, and without a compiler" {
    const t = std.testing;
    const cwd = std.Io.Dir.cwd();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [4096]u8 = undefined;
    const base = try t.allocator.dupeZ(u8, buffer[0..try tmp.dir.realPath(t.io, &buffer)]);
    defer t.allocator.free(base);
    _ = setenv("XDG_CACHE_HOME", base, 1);
    defer _ = setenv("XDG_CACHE_HOME", "target/test-cache", 1);
    var pipe: [2]c.fd_t = undefined;
    try t.expectEqual(0, c.pipe(&pipe));
    defer for (pipe) |fd| {
        _ = c.close(fd);
    };
    const module = try cwd.readFileAlloc(t.io, "target/modules/journal.plain.wasm", t.allocator, .unlimited);
    defer t.allocator.free(module);
    try tmp.dir.createDirPath(t.io, "alone");
    try cwd.copyFile("target/debug/vp-module", tmp.dir, "alone/vp-module", t.io, .{});
    const alone = try std.fmt.allocPrint(t.allocator, "{s}/alone/vp-module", .{base});
    defer t.allocator.free(alone);

    for ([_]struct { []const u8, bool, usize }{
        .{ "target/debug/vp-module", true, 1 }, // makes it
        .{ "target/debug/vp-module", true, 1 }, // finds it
        .{ "target/debug/vp-module", false, 0 }, // finds something else
        .{ "target/debug/vp-module", true, 1 },
        .{ alone, false, 1 },
    }, 0..) |case, round| {
        if (round == 2) {
            var dir = try tmp.dir.openDir(t.io, "viewport/code", .{ .iterate = true });
            defer dir.close(t.io);
            var it = dir.iterate();
            const name = (try it.next(t.io)).?.name;
            try dir.writeFile(t.io, .{ .sub_path = name, .data = "not code" });
        }
        const e = try Engine.start(case[0], module, .{ .pipe = pipe[1] });
        defer e.stop();
        var idle = false;
        for (0..2000) |_| {
            var got = e.take();
            defer got.deinit(gpa);
            for (got.items) |m| {
                try t.expect(m.kind != .end);
                idle = idle or m.kind == .idle;
                gpa.free(m.data);
            }
            if (idle) break;
            try t.io.sleep(.fromMilliseconds(5), .awake);
        }
        try t.expect(idle);
        try t.expectEqual(case[1], e.compiled.load(.acquire));
        var dir = try tmp.dir.openDir(t.io, "viewport/code", .{ .iterate = true });
        defer dir.close(t.io);
        var it = dir.iterate();
        var files: usize = 0;
        while (try it.next(t.io)) |_| files += 1;
        try t.expectEqual(case[2], files);
    }
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, replace: c_int) c_int;
