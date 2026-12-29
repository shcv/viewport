//! The process that a module runs in (module/src/main.rs). It is locked in, so
//! all that it can do is to send messages here. Two threads read and write, so
//! a module that is busy never holds up the shell around it.
const std = @import("std");
const c = std.c;
const child = @import("child.zig");
const Mutex = @import("guests.zig").Mutex;
const Poke = @import("poke.zig").Poke;
const gpa = std.heap.c_allocator;

pub const Kind = enum(u8) { view = 0, ask = 1, end = 2, log = 3, idle = 4, module = 5, _ };
pub const Message = struct { kind: Kind, id: u32, data: []u8 };

pub const MOST = 64 << 20;
/// More than this waits, on either side.
const WAITING = 32 << 20;
const HEAD = 9;

pub const Engine = struct {
    process: child.Child,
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

    /// `program` is the path of `vp-module`.
    pub fn start(program: []const u8, module: []const u8, poke: Poke) !*Engine {
        const e = try gpa.create(Engine);
        errdefer gpa.destroy(e);
        e.* = .{ .process = try .start(gpa, &.{"vp-module"}, .{ .bare = true, .file = program }), .poke = poke, .threads = undefined };
        errdefer e.process.kill();
        try e.send(.module, 0, module);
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
        gpa.destroy(e);
    }

    /// Never waits. From any thread.
    pub fn send(e: *Engine, kind: Kind, id: u32, data: []const u8) !void {
        if (data.len > MOST) return error.TooLarge;
        var head: [HEAD]u8 = undefined;
        std.mem.writeInt(u32, head[0..4], @intCast(data.len), .little);
        head[4] = @intFromEnum(kind);
        std.mem.writeInt(u32, head[5..9], id, .little);
        e.mutex.lock();
        defer e.mutex.unlock();
        if (e.ended) return;
        if (e.out.items.len > MOST + WAITING) return error.TooLarge;
        try e.out.ensureUnusedCapacity(gpa, HEAD + data.len);
        e.out.appendSliceAssumeCapacity(&head);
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

    fn writes(e: *Engine) void {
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

fn receive(fd: c.fd_t) !?Message {
    var head: [HEAD]u8 = undefined;
    if (!try child.readAll(fd, &head)) return null;
    const size = std.mem.readInt(u32, head[0..4], .little);
    if (size > MOST) return error.TooLarge;
    const data = try gpa.alloc(u8, size);
    errdefer gpa.free(data);
    if (size > 0 and !try child.readAll(fd, data)) return error.Truncated;
    return .{ .kind = @enumFromInt(head[4]), .id = std.mem.readInt(u32, head[5..9], .little), .data = data };
}
