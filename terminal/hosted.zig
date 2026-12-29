//! An app that is a module, running inside something else: under the bar of
//! `vp`, or among the lines of a terminal. This starts it, passes on its page
//! and answers what it asks for. Whoever has it decides what it may have, and
//! where on its own page it is.
const std = @import("std");
const vp = @import("viewport");
const package = @import("package.zig");
const grants = @import("grants.zig");
const Broker = @import("broker.zig").Broker;
const Engine = @import("engine.zig").Engine;
const Content = @import("content.zig").Content;
const Talk = @import("talk.zig").Talk;
const Poke = @import("poke.zig").Poke;
const Provider = grants.Provider;
const gpa = std.heap.c_allocator;

/// All of it is borrowed.
pub const Setup = struct {
    /// The path of `vp-module`.
    program: []const u8,
    module: []const u8,
    wants: []const package.Want,
    /// Of the app's server, and the folder that is its own.
    from: []const u8 = "",
    own: []const u8 = "",
    args: []const []const u8 = &.{},
    content: ?*const Content = null,
    /// To the program that offered it.
    talk: ?*Talk = null,
};

pub const Hosted = struct {
    poke: Poke,
    source: ?*vp.proxy.Source = null,
    engine: ?*Engine = null,
    broker: ?*Broker = null,
    /// Why it stopped. Owned.
    ended: ?[]const u8 = null,

    /// `halt` first, if it already runs.
    pub fn begin(h: *Hosted, s: Setup, given: []const Provider) !void {
        std.debug.assert(h.source == null);
        h.forgive();
        errdefer h.halt(null);
        const source = try gpa.create(vp.proxy.Source);
        source.* = vp.proxy.Source.init(gpa) catch |err| {
            gpa.destroy(source);
            return err;
        };
        h.source = source;
        h.engine = try .start(s.program, s.module, h.poke);
        h.broker = try .create(.{ .wants = s.wants, .from = s.from, .own = s.own, .args = s.args, .content = s.content, .offered = s.talk }, h.poke, h.engine.?, answered);
        for (given, 0..) |p, i| try h.broker.?.set(i, p);
    }

    /// The broker's threads use the engine, so they end first. `proxy` is the
    /// one that shows it, if any does.
    pub fn halt(h: *Hosted, proxy: ?*vp.proxy.Proxy) void {
        if (h.broker) |b| b.destroy();
        h.broker = null;
        if (h.engine) |e| e.stop();
        h.engine = null;
        if (h.source) |s| {
            if (proxy) |p| p.forget(s) catch {};
            s.deinit();
            gpa.destroy(s);
        }
        h.source = null;
    }

    pub fn deinit(h: *Hosted, proxy: ?*vp.proxy.Proxy) void {
        h.halt(proxy);
        h.forgive();
    }

    fn forgive(h: *Hosted) void {
        if (h.ended) |text| gpa.free(text);
        h.ended = null;
    }

    fn answered(ctx: *anyopaque, id: u32, data: []const u8) void {
        const e: *Engine = @ptrCast(@alignCast(ctx));
        e.send(.ask, id, data) catch |err| std.log.warn("an answer was lost: {t}", .{err});
    }

    /// There is something to see.
    pub fn ready(h: *const Hosted) bool {
        return if (h.source) |s| s.mirror.tree.root != null else false;
    }

    /// Send what the viewer said to it.
    pub fn write(h: *Hosted) !void {
        const s = h.source orelse return;
        if (s.out.items.len == 0) return;
        if (h.engine) |e| try e.send(.view, 0, s.out.items);
        s.out.clearRetainingCapacity();
    }

    pub const Heard = struct {
        /// Its page is another one.
        page: bool = false,
        /// It ended, or was refused something, or a camera went on or off.
        news: bool = false,
    };

    /// Take what it sent.
    pub fn hear(h: *Hosted, proxy: ?*vp.proxy.Proxy) !Heard {
        const e = h.engine orelse return .{ .news = true };
        var got = e.take();
        defer {
            for (got.items) |m| gpa.free(m.data);
            got.deinit(gpa);
        }
        var out: Heard = .{ .news = got.items.len == 0 };
        for (got.items) |m| switch (m.kind) {
            .view => if (h.look(m.data)) |_| {
                out.page = true;
            } else |err| return h.stopped(proxy, try std.fmt.allocPrint(gpa, "it sent a page that cannot be shown ({t})", .{err})),
            .ask => h.broker.?.ask(m.id, m.data) catch return h.stopped(proxy, try gpa.dupe(u8, "it asked for something in a way that cannot be read")),
            .log => {
                var arena: std.heap.ArenaAllocator = .init(gpa);
                defer arena.deinit();
                std.debug.print("{s}\n", .{package.clean(arena.allocator(), m.data[0..@min(m.data.len, 4096)], 1000) catch ""});
            },
            .end => return h.stopped(proxy, try gpa.dupe(u8, if (m.data.len > 0) m.data else "it did something forbidden, or was stopped from outside")),
            else => {},
        };
        return out;
    }

    fn look(h: *Hosted, bytes: []const u8) !void {
        var left = bytes;
        while (left.len > 0) {
            const f = vp.wire.decodeFrame(left) orelse return error.BadFrame;
            try h.source.?.receive(f.header, f.payload);
            left = left[vp.wire.HEADER_SIZE + f.payload.len ..];
        }
    }

    fn stopped(h: *Hosted, proxy: ?*vp.proxy.Proxy, why: []const u8) Heard {
        h.halt(proxy);
        h.forgive();
        h.ended = why;
        return .{ .news = true };
    }
};
