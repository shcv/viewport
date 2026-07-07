// demo.zig — Renders the same counter-like tree as ../demo.zig, but through
// the wgpu (GPU) render path instead of the CPU framebuffer, so the two can
// be eyeballed (or diffed) side by side.
//
// Run with: zig build gpu-demo [-- out/path.png]
// (default output path: zig-out/gpu-demo.png)
//
// Requires vendor/wgpu-native/lib/libwgpu_native.so (see
// vendor/wgpu-native/VERSION.md — `./fetch.sh` if missing) and a working
// GPU/Vulkan setup; prints a clear message and exits nonzero instead of
// rendering if either is unavailable (see zig/CLAUDE.md's GPU section for
// what "working" requires on an unusual host).

const std = @import("std");
const viewport = @import("viewport");

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var args = try std.process.argsWithAllocator(allocator);
    defer args.deinit();
    _ = args.next(); // argv[0]
    const out_path = args.next() orelse "zig-out/gpu-demo.png";

    var viewer = try viewport.Viewer.initWithTarget(allocator, .headless);
    defer viewer.deinit();
    viewer.initEnv(.{ .display_width = 320, .display_height = 200 });

    // Same tree as ../demo.zig — see that file's comment for the ASCII
    // sketch of the layout.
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
    try viewer.computeLayout(320, 200);

    var renderer = viewport.gpu_wgpu_renderer.Renderer.init(allocator, 320, 200) catch |err| {
        var stderr_buffer: [512]u8 = undefined;
        var stderr_writer = std.fs.File.stderr().writer(&stderr_buffer);
        const stderr = &stderr_writer.interface;
        try stderr.print("gpu-demo: GPU render path unavailable ({s}). See vendor/wgpu-native/VERSION.md and zig/CLAUDE.md's GPU section.\n", .{@errorName(err)});
        try stderr.flush();
        std.process.exit(1);
    };
    defer renderer.deinit();

    var scene = try viewport.gpu_scene.buildScene(allocator, &viewer.viewer_core, viewer.tree.root, &renderer.atlas);
    defer scene.deinit();

    const pixels = try renderer.render(&scene);
    defer allocator.free(pixels);

    const png_bytes = try viewport.png.encodePng(allocator, 320, 200, pixels);
    defer allocator.free(png_bytes);

    if (std.fs.path.dirname(out_path)) |dir| {
        std.fs.cwd().makePath(dir) catch {};
    }
    var file = try std.fs.cwd().createFile(out_path, .{});
    defer file.close();
    try file.writeAll(png_bytes);

    var stdout_buffer: [512]u8 = undefined;
    var stdout_writer = std.fs.File.stdout().writer(&stdout_buffer);
    const stdout = &stdout_writer.interface;
    try stdout.print("adapter: {s} {s} ({s})\n", .{ renderer.adapter_info.vendor, renderer.adapter_info.device, renderer.adapter_info.description });
    try stdout.print("Wrote 320x200 PNG ({d} bytes) to {s}\n", .{ png_bytes.len, out_path });
    try stdout.flush();
}
