//! The display on a desktop. Each message is a line of its input: `@3` shows the
//! third page, and anything else is all pages, with "\n" written for the end of
//! a line. Space and the arrow keys turn the pages, F fills the screen.
//!
//!     printf 'First page\\n\\nSecond page\n@2\n' | viewport-display
//!     viewport-display --picture page.png < messages
//!
//! Another thread reads, because the window must not wait for anything. It only
//! leaves the messages and wakes the window, which takes them when it is next
//! called. The same way works for a connection to a server.
const std = @import("std");
const vp = @import("viewport");
const display = @import("display.zig");
const c = display.c;
const gpa = std.heap.c_allocator;

const Window = struct {
    io: std.Io,
    display: *display.Display,
    mutex: std.Io.Mutex = .init,
    /// What was read and not taken yet.
    waiting: std.ArrayList([]u8) = .empty,

    fn read(window: *Window) !void {
        var buffer: [1 << 20]u8 = undefined;
        var in = std.Io.File.stdin().readerStreaming(window.io, &buffer);
        while (try in.interface.takeDelimiter('\n')) |line| {
            const message = try std.mem.replaceOwned(u8, gpa, line, "\\n", "\n");
            window.mutex.lockUncancelable(window.io);
            defer window.mutex.unlock(window.io);
            try window.waiting.append(gpa, message);
            c.vp_window_wake();
        }
    }

    fn reading(window: *Window) void {
        window.read() catch |err| std.log.err("no more messages: {t}", .{err});
    }

    fn take(window: *Window) !void {
        window.mutex.lockUncancelable(window.io);
        defer window.mutex.unlock(window.io);
        for (window.waiting.items) |message| {
            defer gpa.free(message);
            try window.display.receive(message);
        }
        window.waiting.clearRetainingCapacity();
    }

    fn onEvent(user: ?*anyopaque, view: [*c]const c.VpView, event: [*c]const c.VpEvent, out: [*c]c.VpFrame) callconv(.c) i32 {
        const window: *Window = @ptrCast(@alignCast(user.?));
        window.take() catch return -1;
        return display.onEvent(window.display, view, event, out);
    }
};

pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.next();
    const picture = if (args.next()) |arg| if (std.mem.eql(u8, arg, "--picture")) args.next() orelse return error.MissingFile else return error.UnknownOption else null;

    var table: c.VpTextTable = undefined;
    const text = c.vp_text_new(&table) orelse return error.NoText;
    defer c.vp_text_free(text);
    const shown = try display.Display.create(&table);
    defer shown.destroy();
    var window: Window = .{ .io = init.io, .display = shown };
    if (picture) |file| {
        try window.read();
        return paint(&window, file);
    }
    // It may wait for input until the program ends.
    (try std.Thread.spawn(.{}, Window.reading, .{&window})).detach();
    const settings: c.VpWindow = .{ .title = "Display", .width = 1280, .height = 720 };
    if (c.vp_window_run(&settings, Window.onEvent, &window) < 0) {
        std.log.err("{s}", .{c.vp_runtime_error()});
        return error.NoWindow;
    }
}

/// The same without a window, for tests and for agents.
fn paint(window: *Window, file: []const u8) !void {
    const width = 1280;
    const height = 720;
    const view: c.VpView = .{ .width = width, .height = height, .scale = 1 };
    const device = c.vp_device_new(width, height, c.VP_AUTO) orelse return error.NoGraphics;
    defer c.vp_device_free(device);
    var out: c.VpFrame = undefined;
    // Without a time nothing moves, and everything is where it ends up.
    var event = std.mem.zeroes(c.VpEvent);
    event.kind = .{ .ptr = "layout", .len = 6 };
    if (Window.onEvent(window, &view, &event, &out) < 0) return error.NotBuilt;
    if (c.vp_device_render(device, &out.scene) < 0) return error.NotDrawn;
    const pixels = try gpa.alloc(u8, width * height * 4);
    defer gpa.free(pixels);
    if (c.vp_device_read(device, pixels.ptr, pixels.len) < 0) return error.NotRead;
    const png = try vp.png.encodePng(gpa, width, height, pixels);
    defer gpa.free(png);
    try std.Io.Dir.cwd().writeFile(window.io, .{ .sub_path = file, .data = png });
}
