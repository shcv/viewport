//! The modules that show files among the lines of a terminal: which ones there
//! are, and those that run. They get the file and nothing else, so nobody has
//! to be asked. Only a few run at a time. One that is out of sight for long
//! stops, and starts again when its lines are back.
const std = @import("std");
const vp = @import("viewport");
const apps_mod = @import("apps.zig");
const package = @import("package.zig");
const grants = @import("grants.zig");
const Hosted = @import("hosted.zig").Hosted;
const Content = @import("content.zig").Content;
const Allocator = std.mem.Allocator;
const gpa = std.heap.c_allocator;

/// So many keep running out of sight.
const KEPT = 4;

pub const Module = struct { bytes: []const u8, about: package.About };

pub const Viewer = struct {
    all: *Viewers,
    module: *const Module,
    content: Content,
    kind: []const u8,
    /// Of a picture, if its first bytes say so.
    size: ?[2]u32,
    hosted: Hosted,
    /// The last frame that it was in.
    turn: u64 = 0,

    pub fn destroy(v: *Viewer) void {
        v.all.drop(v);
        v.hosted.deinit(v.all.proxy);
        v.content.close();
        gpa.free(v.content.name);
        gpa.destroy(v);
    }

    /// It is in sight. Null while there is nothing that could be mounted.
    pub fn show(v: *Viewer) ?*vp.proxy.Source {
        const all = v.all;
        v.turn = all.turn;
        if (v.hosted.source == null and v.hosted.ended == null) all.begin(v) catch |err| {
            v.hosted.halt(all.proxy);
            v.hosted.ended = std.fmt.allocPrint(gpa, "it could not be started ({t})", .{err}) catch null;
        };
        return v.hosted.source;
    }
};

pub const Viewers = struct {
    io: std.Io,
    wake: *const fn () callconv(.c) void,
    /// Where all of them are shown, once there is one.
    proxy: ?*vp.proxy.Proxy = null,
    /// Of modules, which are never let go: those that run borrow from them.
    arena: std.heap.ArenaAllocator = .init(gpa),
    program: ?[:0]const u8 = null,
    found: std.StringArrayHashMapUnmanaged(*const Module) = .empty,
    running: std.ArrayList(*Viewer) = .empty,
    turn: u64 = 1,

    pub fn deinit(all: *Viewers) void {
        all.found.deinit(gpa);
        all.running.deinit(gpa);
        all.arena.deinit();
    }

    /// The settings may be others now.
    pub fn forget(all: *Viewers) void {
        all.found.clearRetainingCapacity();
    }

    /// Which one shows this kind, if any does.
    pub fn find(all: *Viewers, kind: []const u8) ?*const Module {
        if (all.found.get(kind)) |m| return m;
        const m = all.load(kind) catch |err| {
            std.log.warn("no app for {s}: {t}", .{ kind, err });
            return null;
        };
        return m;
    }

    fn load(all: *Viewers, kind: []const u8) !?*const Module {
        const a = all.arena.allocator();
        if (all.program == null) all.program = (try apps_mod.engine(a, all.io)) orelse return null;
        // What is read on the way there does not have to stay.
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var apps: apps_mod.Apps = try .load(scratch.allocator(), all.io);
        const file = (try apps.forKind(kind)) orelse return null;
        // An address would take a while, and the window waits for this.
        if (std.mem.indexOf(u8, file, "://") != null) return null;
        const m = try a.create(Module);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(all.io, file, a, .limited(package.MOST));
        m.* = .{ .bytes = bytes, .about = (try package.read(a, bytes, std.fs.path.stem(file))).about };
        const shows = for (m.about.wants) |*want| {
            if (grants.interfaceOf(want) == .content) break true;
        } else false;
        if (!shows) return null;
        try all.found.put(gpa, try a.dupe(u8, kind), m);
        return m;
    }

    /// Null if nothing shows this. It starts once it is in sight.
    pub fn create(all: *Viewers, name: []const u8, kind: []const u8, bytes: []const u8) !?*Viewer {
        const m = all.find(kind) orelse return null;
        const own = all.found.getKey(kind).?;
        const called = try gpa.dupe(u8, std.fs.path.basename(name));
        errdefer gpa.free(called);
        const content: Content = try .of(called, own, bytes);
        errdefer content.close();
        const v = try gpa.create(Viewer);
        v.* = .{ .all = all, .module = m, .content = content, .kind = own, .size = @import("kinds.zig").size(bytes), .hosted = .{ .poke = .{ .call = all.wake } } };
        return v;
    }

    fn begin(all: *Viewers, v: *Viewer) !void {
        try all.running.ensureUnusedCapacity(gpa, 1);
        const given = try gpa.alloc(grants.Provider, v.module.about.wants.len);
        defer gpa.free(given);
        for (given, v.module.about.wants) |*to, *want| to.* = if (grants.interfaceOf(want) == .content) .given else .none;
        try v.hosted.begin(.{ .program = all.program.?, .module = v.module.bytes, .wants = v.module.about.wants, .content = &v.content }, given);
        all.running.appendAssumeCapacity(v);
    }

    fn drop(all: *Viewers, v: *Viewer) void {
        for (all.running.items, 0..) |each, i| if (each == v) {
            _ = all.running.orderedRemove(i);
            return;
        };
    }

    /// Before each frame: what they sent.
    pub fn read(all: *Viewers) void {
        var i: usize = 0;
        while (i < all.running.items.len) {
            const v = all.running.items[i];
            _ = v.hosted.hear(all.proxy) catch |err| std.log.warn("{s}: {t}", .{ v.module.about.name, err });
            if (v.hosted.source == null) _ = all.running.orderedRemove(i) else i += 1;
        }
        while (all.running.items.len > KEPT) {
            var oldest: usize = 0;
            for (all.running.items, 0..) |v, k| if (v.turn < all.running.items[oldest].turn) {
                oldest = k;
            };
            const v = all.running.items[oldest];
            if (v.turn >= all.turn) break;
            v.hosted.halt(all.proxy);
            _ = all.running.orderedRemove(oldest);
        }
        all.turn += 1;
    }

    /// After each frame: what the user did in them.
    pub fn write(all: *Viewers) void {
        for (all.running.items) |v| v.hosted.write() catch |err| std.log.warn("{s}: {t}", .{ v.module.about.name, err });
    }
};
