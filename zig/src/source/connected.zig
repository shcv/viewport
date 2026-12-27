//! Runs an app in a viewer that is already there: the terminal it was started
//! from, if that is ours. `VIEWPORT` says where (specs/transport.md).
const std = @import("std");
const platform = @import("../core/platform.zig");
const transport = @import("../core/transport.zig");
const ui_mod = @import("ui.zig");
const remote = @import("remote.zig");

/// Null if there is no viewer, or none on this computer.
pub fn connect() transport.Error!?transport.Conn {
    const start = "unix://";
    const uri = platform.getenv("VIEWPORT") orelse return null;
    if (!std.mem.startsWith(u8, uri, start)) return null;
    var buffer: [256]u8 = undefined;
    const path = uri[start.len..];
    if (path.len > buffer.len) return error.System;
    return try .connect(std.Uri.percentDecodeBackwards(&buffer, path));
}

/// Until the viewer closes it, or `done.*` is true after building a page.
pub fn run(gpa: std.mem.Allocator, conn: *transport.Conn, done: *const bool, ctx: *anyopaque, build: *const fn (*anyopaque, *ui_mod.Ui) void) !void {
    var host: ui_mod.Host = try .init(gpa);
    defer host.deinit();
    const clock: platform.Timer = .start();
    var session: remote.Session = .init(gpa, &host, .{ .width = 0, .height = 0, .time = 0 }, ctx, build);
    defer session.deinit();
    try session.start();
    while (true) {
        try conn.send(session.out.items);
        session.out.clearRetainingCapacity();
        if (done.*) return;
        const some = try conn.ready(if (host.wait()) |ms| @intFromFloat(@min(60_000, @ceil(ms))) else -1);
        session.view.time = @as(f64, @floatFromInt(clock.read())) / 1e6;
        if (!some) {
            try session.step(.frame, null);
            continue;
        }
        const m = conn.receive(gpa) catch |err| if (err == error.Disconnected) return else return err;
        const message = m orelse return;
        defer gpa.free(message.payload);
        try session.receive(message.header, message.payload);
    }
}
