//! The gallery on a desktop. `--smoke` closes the window after three frames.
const std = @import("std");
const app = @import("app.zig");
const c = app.c;

pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();
    _ = args.next();
    const smoke = if (args.next()) |arg| std.mem.eql(u8, arg, "--smoke") else false;
    var table: c.VpTextTable = undefined;
    const text = c.vp_text_new(&table) orelse return error.NoText;
    defer c.vp_text_free(text);
    const gallery = try app.App.create(&table);
    defer gallery.destroy();
    const window: c.VpWindow = .{ .title = "Viewport gallery", .width = 1100, .height = 760, .frame_limit = if (smoke) 3 else 0 };
    if (c.vp_window_run(&window, app.onEvent, gallery) < 0) {
        std.log.err("{s}", .{c.vp_runtime_error()});
        return error.NoWindow;
    }
}
