//! Pictures for an app that wants a camera, from whatever the user chose. They
//! come from ffmpeg, except a color, and only while the app asks for them.
const std = @import("std");
const c = std.c;
const Allocator = std.mem.Allocator;
const Child = @import("child.zig").Child;
const Provider = @import("grants.zig").Provider;

pub const MOST_SIDE = 1920;
const PER_SECOND = 30;
const still = [_][]const u8{ ".png", ".jpg", ".jpeg", ".webp", ".bmp", ".tif", ".tiff", ".avif" };

pub const Error = error{ Denied, Failed, BadSize, NoProgram, Interrupted, OutOfMemory };

pub const Camera = struct {
    gpa: Allocator,
    size: [2]u32 = .{ 0, 0 },
    source: ?Child = null,
    /// The last whole one, and the one that is coming.
    shown: []u8 = &.{},
    next: []u8 = &.{},
    at: usize = 0,
    /// There was one at all.
    any: bool = false,
    /// Nothing more will come, and the last one stays.
    over: bool = false,
    /// When the last one was given out, in milliseconds.
    given: i64 = 0,

    pub fn stop(k: *Camera) void {
        if (k.source) |*s| s.kill();
        k.gpa.free(k.shown);
        k.gpa.free(k.next);
        k.* = .{ .gpa = k.gpa };
    }

    /// The next picture, straight RGBA. It is gone with the next call. `stopped`
    /// can be read when it should give up.
    pub fn frame(k: *Camera, p: Provider, width: u32, height: u32, stopped: c.fd_t) Error![]const u8 {
        if (p == .none) return error.Denied;
        if (width == 0 or height == 0 or width > MOST_SIDE or height > MOST_SIDE or @as(u64, width) * height > 1920 * 1080) return error.BadSize;
        if (k.size[0] != width or k.size[1] != height) {
            k.stop();
            errdefer k.stop();
            k.shown = try k.gpa.alloc(u8, @as(usize, width) * height * 4);
            k.next = try k.gpa.alloc(u8, k.shown.len);
            k.size = .{ width, height };
            if (p == .color) {
                for (std.mem.bytesAsSlice([4]u8, k.shown)) |*to| to.* = .{ p.color[0], p.color[1], p.color[2], 255 };
                k.any = true;
                k.over = true;
            } else k.source = try k.open(p, width, height);
        }
        // Not faster than a camera would be.
        while (true) {
            const early = k.given + 1000 / PER_SECOND - now();
            if (early <= 0) break;
            if (try waits(stopped, null, @intCast(early)) == .stopped) return error.Interrupted;
        }
        if (!k.over) try k.read(stopped);
        k.given = now();
        return k.shown;
    }

    fn open(k: *Camera, p: Provider, width: u32, height: u32) Error!Child {
        var arena: std.heap.ArenaAllocator = .init(k.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var argv: std.ArrayList([]const u8) = .empty;
        if (p == .command) {
            const with = try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, p.command, "{width}", try std.fmt.allocPrint(a, "{d}", .{width})), "{height}", try std.fmt.allocPrint(a, "{d}", .{height}));
            try argv.appendSlice(a, &.{ "/bin/sh", "-c", with });
        } else {
            try argv.appendSlice(a, &.{ "ffmpeg", "-nostdin", "-loglevel", "error" });
            switch (p) {
                .device => |d| try argv.appendSlice(a, &.{ "-f", if (@import("builtin").os.tag == .linux) "v4l2" else "avfoundation", "-i", d }),
                .file => |f| {
                    const is_still = for (still) |end| {
                        if (std.ascii.endsWithIgnoreCase(f, end)) break true;
                    } else false;
                    if (!is_still) try argv.appendSlice(a, &.{ "-re", "-stream_loop", "-1" });
                    // Nothing that a file names can be read in its place.
                    try argv.appendSlice(a, &.{ "-protocol_whitelist", "file", "-i", try std.fmt.allocPrint(a, "file:{s}", .{f}) });
                    if (is_still) try argv.appendSlice(a, &.{ "-frames:v", "1" });
                },
                else => unreachable,
            }
            // Filled, and cut off where the shape is another one.
            try argv.appendSlice(a, &.{ "-an", "-vf", try std.fmt.allocPrint(a, "scale={d}:{d}:force_original_aspect_ratio=increase,crop={d}:{d}", .{ width, height, width, height }), "-pix_fmt", "rgba", "-f", "rawvideo", "-" });
        }
        var made = Child.start(k.gpa, argv.items, .{}) catch |err| return switch (err) {
            error.NoProgram => error.NoProgram,
            error.OutOfMemory => error.OutOfMemory,
            else => error.Failed,
        };
        made.finish();
        return made;
    }

    /// At least one picture, and those after it that are there already.
    fn read(k: *Camera, stopped: c.fd_t) Error!void {
        const fd = k.source.?.out;
        var fresh = false;
        while (true) {
            switch (try waits(stopped, fd, if (!fresh) -1 else if (k.at > 0) 100 else 0)) {
                .stopped => return error.Interrupted,
                .late => return,
                .ready => {},
            }
            const n = c.read(fd, k.next[k.at..].ptr, k.next.len - k.at);
            if (n < 0) {
                if (c.errno(n) == .INTR) continue;
                return error.Failed;
            }
            if (n == 0) {
                const good = k.source.?.wait();
                k.source = null;
                k.over = true;
                if (k.any) return;
                std.log.info("no pictures for the camera (it ended with {?d})", .{good});
                // The next request tries again.
                k.stop();
                return error.Failed;
            }
            k.at += @intCast(n);
            if (k.at < k.next.len) continue;
            std.mem.swap([]u8, &k.shown, &k.next);
            k.at = 0;
            k.any = true;
            fresh = true;
        }
    }
};

fn waits(stopped: c.fd_t, fd: ?c.fd_t, ms: i32) Error!enum { stopped, ready, late } {
    var fds = [_]c.pollfd{ .{ .fd = stopped, .events = c.POLL.IN, .revents = 0 }, .{ .fd = fd orelse -1, .events = c.POLL.IN, .revents = 0 } };
    while (true) {
        const n = c.poll(&fds, 2, ms);
        if (n < 0) {
            if (c.errno(n) == .INTR) continue;
            return error.Failed;
        }
        if (fds[0].revents != 0) return .stopped;
        return if (n == 0) .late else .ready;
    }
}

pub fn now() i64 {
    var at: c.timespec = undefined;
    _ = c.clock_gettime(.MONOTONIC, &at);
    return at.sec * 1000 + @divFloor(at.nsec, 1000_000);
}

const t = std.testing;

test "whatever satisfies the interface" {
    var nudge: [2]c.fd_t = undefined;
    _ = c.pipe2(&nudge, .{ .CLOEXEC = true });
    defer for (nudge) |fd| {
        _ = c.close(fd);
    };
    var k: Camera = .{ .gpa = t.allocator };
    defer k.stop();
    try t.expectError(error.Denied, k.frame(.none, 4, 4, nudge[0]));
    try t.expectError(error.BadSize, k.frame(.{ .color = .{ 1, 2, 3 } }, 4, 5000, nudge[0]));
    const pixels = try k.frame(.{ .color = .{ 1, 2, 3 } }, 4, 2, nudge[0]);
    try t.expectEqual(32, pixels.len);
    try t.expectEqualSlices(u8, &.{ 1, 2, 3, 255, 1 }, pixels[0..5]);
    // As fast as a camera, and no faster.
    const begun = now();
    for (0..3) |_| _ = try k.frame(.{ .color = .{ 1, 2, 3 } }, 4, 2, nudge[0]);
    try t.expect(now() - begun >= 90);
    k.stop();

    // A program, and one that ends: the last picture stays.
    const two: Provider = .{ .command = "head -c $(({width}*{height}*4)) /dev/zero; sleep 0.1; printf '%0*d' $(({width}*{height}*4)) 0" };
    try t.expectEqual(0, (try k.frame(two, 3, 3, nudge[0]))[0]);
    try t.expectEqual('0', (try k.frame(two, 3, 3, nudge[0]))[0]);
    try t.expectEqual('0', (try k.frame(two, 3, 3, nudge[0]))[0]);
    k.stop();
    try t.expectError(error.Failed, k.frame(.{ .command = "exit 3" }, 3, 3, nudge[0]));

    // One that never answers can be given up.
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(fd: c.fd_t) void {
            _ = c.poll(@constCast(&[_]c.pollfd{}), 0, 50);
            _ = c.write(fd, "x", 1);
        }
    }.run, .{nudge[1]});
    try t.expectError(error.Interrupted, k.frame(.{ .command = "exec sleep 60" }, 3, 3, nudge[0]));
    thread.join();
}
