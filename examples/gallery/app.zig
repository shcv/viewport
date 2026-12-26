//! Connects the gallery to Viewport's runtime. This is all that a page needs,
//! and `main.zig` opens a window with it.
const std = @import("std");
const vp = @import("viewport");
const Gallery = @import("gallery.zig").Gallery;
pub const c = @cImport({
    @cInclude("viewport_runtime.h");
});
const allocator = if (@import("builtin").cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.c_allocator;

pub const App = struct {
    host: vp.ui.Host,
    gallery: Gallery,
    text: vp.shared_text.Table,
    arena: std.heap.ArenaAllocator = .init(allocator),

    pub fn create(text: ?*const c.VpTextTable) !*App {
        const app = try allocator.create(App);
        errdefer allocator.destroy(app);
        var host = try vp.ui.Host.init(allocator);
        errdefer host.deinit();
        host.files.able = true;
        app.* = .{ .host = host, .gallery = try .init(allocator), .text = @as(*const vp.shared_text.Table, @ptrCast(@alignCast(text.?))).* };
        return app;
    }

    fn update(app: *App, view: *const c.VpView, e: *const c.VpEvent, out: *c.VpFrame) !bool {
        const host = &app.host;
        const g = &app.gallery;
        _ = app.arena.reset(.retain_capacity);
        const a = app.arena.allocator();
        var stack = app.text.asTextStack();
        var faces = try vp.faces.Table.build(a, &.{}, g.user(), app.text.fonts());
        stack.faces = &faces;
        const event = try host.read(.{ .kind = slice(e.kind), .text = slice(e.text), .x = e.x, .y = e.y, .target = e.target, .modifiers = e.modifiers, .a = e.a, .b = e.b, .dx = e.dx, .dy = e.dy, .zoom = e.zoom, .data = slice(e.data) });
        try host.begin(.{ .width = view.width, .height = view.height, .stack = &stack, .time = if (e.time > 0) e.time else null, .still = e.less_motion != 0, .main = if (e.command_key != 0) .command else .control }, event);
        while (try host.next()) |ui| {
            g.build(ui);
            // The next round measures with the new size.
            faces = try .build(a, &.{}, g.user(), app.text.fonts());
        }
        try host.viewer.setDark(g.dark);
        if (!host.replayed) try g.drawing.draw(host);
        const frame = try host.finish();
        out.same = @intFromBool(host.same);
        if (host.same) return host.handled;
        // The frame may be drawn many times, so not in its own memory.
        var shown = frame.*;
        shown.arena = a;
        out.scene = @bitCast(try shown.drawList(view.scale));
        const state = try host.state(a, frame);
        const data = host.files.data.items;
        out.state = .{ .ptr = state.ptr, .len = state.len };
        out.data = .{ .ptr = data.ptr, .len = data.len };
        frame.stack = null;
        return host.handled;
    }

    pub fn destroy(app: *App) void {
        app.gallery.deinit();
        app.host.deinit();
        app.arena.deinit();
        allocator.destroy(app);
    }
};

fn slice(b: c.VpBytes) []const u8 {
    return if (b.len == 0) "" else b.ptr[0..b.len];
}

pub fn onEvent(user: ?*anyopaque, view: [*c]const c.VpView, event: [*c]const c.VpEvent, out: [*c]c.VpFrame) callconv(.c) i32 {
    const app: *App = @ptrCast(@alignCast(user.?));
    const handled = app.update(view.?, event.?, out.?) catch |err| return -@as(i32, @intFromError(err));
    return @intFromBool(handled);
}

fn onDestroy(user: ?*anyopaque) callconv(.c) void {
    App.destroy(@ptrCast(@alignCast(user.?)));
}

export fn vp_web_open(text: [*c]const c.VpTextTable, out: [*c]c.VpClient) i32 {
    const app = App.create(text) catch return -1;
    out[0].user = app;
    out[0].update = onEvent;
    out[0].destroy = onDestroy;
    return 0;
}
