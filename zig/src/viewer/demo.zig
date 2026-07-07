// demo.zig — Renders a small counter-like tree to a PNG file via the
// framebuffer render target, so a human can eyeball phase-3 pixel output.
//
// Run with: zig build demo [-- out/path.png]
// (default output path: zig-out/demo.png)

const std = @import("std");
const viewport = @import("viewport");

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var args = try std.process.argsWithAllocator(allocator);
    defer args.deinit();
    _ = args.next(); // argv[0]
    const out_path = args.next() orelse "zig-out/demo.png";

    var viewer = try viewport.Viewer.initWithTarget(allocator, .{ .framebuffer = .{ .ptr = 0 } });
    defer viewer.deinit();

    viewer.initEnv(.{ .display_width = 320, .display_height = 200 });

    // box(column, padding=12, gap=8)
    //   text("Counter App", bold)
    //   separator
    //   text("Count: 3")
    //   box(row, gap=8)
    //     box(border, padding=[4,10]) text("+", bold, interactive)
    //     box(border, padding=[4,10]) text("-", bold, interactive)

    var plus_children = [_]viewport.VNode{
        .{ .id = 6, .node_type = .text, .props = .{ .content = "+", .weight = .bold, .interactive = .clickable }, .children = &.{} },
    };
    var minus_children = [_]viewport.VNode{
        .{ .id = 8, .node_type = .text, .props = .{ .content = "-", .weight = .bold, .interactive = .clickable }, .children = &.{} },
    };
    var button_children = [_]viewport.VNode{
        .{
            .id = 5,
            .node_type = .box,
            .props = .{
                .padding = .{ .axis = .{ 4, 10 } },
                .border = .{ .width = 1, .color = "#3355cc" },
                .background = "#eef2ff",
                .interactive = .clickable,
            },
            .children = &plus_children,
        },
        .{
            .id = 7,
            .node_type = .box,
            .props = .{
                .padding = .{ .axis = .{ 4, 10 } },
                .border = .{ .width = 1, .color = "#cc3355" },
                .background = "#fff0f2",
                .interactive = .clickable,
            },
            .children = &minus_children,
        },
    };
    var children = [_]viewport.VNode{
        .{ .id = 2, .node_type = .text, .props = .{ .content = "Counter App", .weight = .bold, .size = 16 }, .children = &.{} },
        .{ .id = 3, .node_type = .separator, .props = .{}, .children = &.{} },
        .{ .id = 4, .node_type = .text, .props = .{ .content = "Count: 3" }, .children = &.{} },
        .{ .id = 9, .node_type = .box, .props = .{ .direction = .row, .gap = 8 }, .children = &button_children },
    };
    const root = viewport.VNode{
        .id = 1,
        .node_type = .box,
        .props = .{ .direction = .column, .padding = .{ .uniform = 12 }, .gap = 8, .background = "#ffffff" },
        .children = &children,
    };

    try viewer.setTree(root);

    const ss = try viewer.screenshot();
    defer allocator.free(ss.data);

    if (std.fs.path.dirname(out_path)) |dir| {
        std.fs.cwd().makePath(dir) catch {};
    }
    var file = try std.fs.cwd().createFile(out_path, .{});
    defer file.close();
    try file.writeAll(ss.data);

    var stdout_buffer: [256]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
    const stdout = &stdout_writer.interface;
    try stdout.print("Wrote {d}x{d} PNG ({d} bytes) to {s}\n", .{ ss.width, ss.height, ss.data.len, out_path });
    try stdout.flush();
}
