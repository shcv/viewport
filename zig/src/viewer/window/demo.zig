// demo.zig (window/) — opens a real GLFW window showing the same
// counter-like tree as ../demo.zig / ../gpu/demo.zig, rendered live via the
// windowed wgpu surface (window_viewer.zig) instead of a one-shot PNG.
// Clicking the +/- buttons actually updates the on-screen count: pointer
// events route through the viewer's existing input path (ViewerCore cells),
// the demo subscribes to the `click` input cell, and on each delivery
// applies a PATCH to the "Count: N" text node — the same click → input
// cell → app-side handler → PATCH path a real split source/viewer process
// pair would use, just collapsed into one binary for this demo (there is
// no separate "app process" here, matching ../demo.zig's and
// ../gpu/demo.zig's existing single-binary posture).
//
// Run with: zig build window [-- --frames N] [-- --screenshot PATH]
//   --frames N       auto-quit after N frames (smoke testing; no window
//                     manager interaction needed)
//   --screenshot PATH  write a PNG. Surface readback (reading the frame
//                     that was just presented back off the GPU) would need
//                     an extra CopySrc-usage staging texture the swapchain
//                     image doesn't have by default and reconfiguring the
//                     surface's usage flags for a one-off debug feature
//                     seemed like the wrong tradeoff — so this renders one
//                     *headless* frame of the exact same tree instead (same
//                     scene, same pipelines, same shared recordSceneDraws
//                     path, via gpu/wgpu_renderer.zig's offscreen Renderer)
//                     and writes that. Pixels match what's on screen;
//                     they're just produced by the offscreen path, not a
//                     surface readback. See the flag's handling below for
//                     exactly where this happens.
//
// Requires the same environment as `zig build gpu-demo` (vendored
// wgpu-native .so — see vendor/wgpu-native/VERSION.md) *plus* a reachable
// GLFW (see zig/CLAUDE.md's window section for the sandbox recipe: this
// dev machine needs a Guix-built GLFW + libX11 alongside the existing
// Guix Mesa/Vulkan workaround, all for the same underlying reason — mixing
// this Guix-glibc Zig toolchain's dlopen with system-glibc shared objects
// is unsound).

const std = @import("std");
const viewport = @import("viewport");
const window_viewer = viewport.window_viewer;
const glfw = viewport.window_glfw;

const WIDTH: u32 = 320;
const HEIGHT: u32 = 200;

// Node ids, matching ../demo.zig / ../gpu/demo.zig's tree exactly (so the
// three demos stay visually comparable).
const ROOT_ID = 1;
const TITLE_ID = 2;
const SEP_ID = 3;
const COUNT_ID = 4;
const PLUS_BOX_ID = 5;
const PLUS_TEXT_ID = 6;
const MINUS_BOX_ID = 7;
const MINUS_TEXT_ID = 8;
const BUTTONS_ROW_ID = 9;

/// Scratch storage for the tree's child slices, owned by the caller for the
/// duration of a single `setTree`/`applyPatches` call (matches
/// `../demo.zig`/`../gpu/demo.zig`'s "var children = [_]VNode{...}" pattern
/// — `VNode.children` is `[]VNode`, a mutable slice, so these can't be
/// anonymous `&.{...}` literals the way the props fields are).
const TreeScratch = struct {
    plus_children: [1]viewport.VNode = undefined,
    minus_children: [1]viewport.VNode = undefined,
    button_children: [2]viewport.VNode = undefined,
    row_children: [1]viewport.VNode = undefined,
    root_children: [4]viewport.VNode = undefined,
};

fn buildTree(count: i32, buf: []u8, scratch: *TreeScratch) !viewport.VNode {
    const count_text = try std.fmt.bufPrint(buf, "Count: {d}", .{count});

    scratch.plus_children = .{
        .{ .id = PLUS_TEXT_ID, .node_type = .text, .props = .{ .content = "+", .weight = .bold, .interactive = .clickable }, .children = &.{} },
    };
    scratch.minus_children = .{
        .{ .id = MINUS_TEXT_ID, .node_type = .text, .props = .{ .content = "-", .weight = .bold, .interactive = .clickable }, .children = &.{} },
    };
    scratch.button_children = .{
        .{
            .id = PLUS_BOX_ID,
            .node_type = .box,
            .props = .{ .padding = .{ .axis = .{ 4, 10 } }, .border = .{ .width = 1, .color = .{ .literal = "#3355cc" } }, .background = .{ .literal = "#eef2ff" }, .interactive = .clickable },
            .children = &scratch.plus_children,
        },
        .{
            .id = MINUS_BOX_ID,
            .node_type = .box,
            .props = .{ .padding = .{ .axis = .{ 4, 10 } }, .border = .{ .width = 1, .color = .{ .literal = "#cc3355" } }, .background = .{ .literal = "#fff0f2" }, .interactive = .clickable },
            .children = &scratch.minus_children,
        },
    };
    scratch.row_children = .{
        .{ .id = BUTTONS_ROW_ID, .node_type = .box, .props = .{ .direction = .row, .gap = 8 }, .children = &scratch.button_children },
    };
    scratch.root_children = .{
        .{ .id = TITLE_ID, .node_type = .text, .props = .{ .content = "Counter App (windowed)", .weight = .bold, .size = 16 }, .children = &.{} },
        .{ .id = SEP_ID, .node_type = .separator, .props = .{}, .children = &.{} },
        .{ .id = COUNT_ID, .node_type = .text, .props = .{ .content = count_text }, .children = &.{} },
        scratch.row_children[0],
    };

    return .{
        .id = ROOT_ID,
        .node_type = .box,
        .props = .{ .direction = .column, .padding = .{ .uniform = 12 }, .gap = 8, .background = .{ .literal = "#ffffff" } },
        .children = &scratch.root_children,
    };
}

/// App-side state the GLFW callbacks (which only get a `*Window` back from
/// C) reach through `glfwGetWindowUserPointer`/`glfwSetWindowUserPointer`.
const AppState = struct {
    allocator: std.mem.Allocator,
    viewer: viewport.Viewer,
    renderer: *window_viewer.WindowRenderer,
    count: i32 = 3,
    now_ms: i64 = 0,
    dirty: bool = true,
    resized: bool = false,
    frame_count: u64 = 0,

    // Pointer state tracked across GLFW's separate pos/button callbacks —
    // GLFW reports button and position independently (unlike a synthetic
    // Viewport pointer_down event, which carries both), so the demo caches
    // the last-known cursor position for use when a button event arrives.
    cursor_x: f32 = 0,
    cursor_y: f32 = 0,
    layout_result: ?viewport.layout.LayoutResult = null,

    fn applyClick(self: *AppState, target: ?u32) void {
        if (target == null) return;
        if (target.? != PLUS_BOX_ID and target.? != PLUS_TEXT_ID and target.? != MINUS_BOX_ID and target.? != MINUS_TEXT_ID) return;

        if (target.? == PLUS_BOX_ID or target.? == PLUS_TEXT_ID) {
            self.count += 1;
        } else {
            self.count -= 1;
        }

        var buf: [32]u8 = undefined;
        const count_text = std.fmt.bufPrint(&buf, "Count: {d}", .{self.count}) catch return;
        self.viewer.applyPatches(&.{
            .{ .target = COUNT_ID, .set = .{ .content = count_text } },
        }) catch {};
        self.dirty = true;
    }

    /// Drains cell updates the click subscription produced during the last
    /// `processInputEvent`/`tick` call, applying the app-side counter PATCH
    /// for each one (see module doc comment: click → input cell → PATCH).
    fn drainClickUpdates(self: *AppState) void {
        for (self.viewer.pending_cell_updates.items) |*update| {
            if (update.slot == @intFromEnum(viewport.slots.InputCell.click)) {
                var target: ?u32 = null;
                if (update.value.get("target")) |scalar| {
                    if (scalar == .number) target = @intFromFloat(scalar.number);
                }
                self.applyClick(target);
            }
            update.deinit(self.allocator);
        }
        self.viewer.pending_cell_updates.clearRetainingCapacity();
        for (self.viewer.pending_cell_errors.items) |*e| {
            _ = e;
        }
        self.viewer.pending_cell_errors.clearRetainingCapacity();
    }

    fn relayout(self: *AppState) void {
        if (self.layout_result) |*old| old.deinit(self.allocator);
        self.layout_result = null;
        const root = self.viewer.tree.root orelse return;
        var engine = viewport.layout.LayoutEngine.init(self.allocator);
        defer engine.deinit();
        self.layout_result = engine.layout(root, @floatFromInt(self.renderer.width), @floatFromInt(self.renderer.height)) catch null;
    }

    fn hitTargetAt(self: *AppState, x: f32, y: f32) ?u32 {
        const result = self.layout_result orelse return null;
        const node = viewport.layout.interactiveTargetAt(&result, x, y, .clickable) orelse return null;
        return node.id;
    }
};

fn onFramebufferSize(window: ?*glfw.Window, width: c_int, height: c_int) callconv(.c) void {
    const state: *AppState = @ptrCast(@alignCast(window_viewer_getUserPointer(window) orelse return));
    if (width <= 0 or height <= 0) return;
    state.renderer.resize(@intCast(width), @intCast(height));
    state.viewer.updateEnv(.{ .display_width = @intCast(width), .display_height = @intCast(height) });
    state.resized = true;
    state.dirty = true;
}

fn onCursorPos(window: ?*glfw.Window, xpos: f64, ypos: f64) callconv(.c) void {
    const state: *AppState = @ptrCast(@alignCast(window_viewer_getUserPointer(window) orelse return));
    state.cursor_x = @floatCast(xpos);
    state.cursor_y = @floatCast(ypos);
    const target = state.hitTargetAt(state.cursor_x, state.cursor_y);
    state.viewer.viewer_core.processInputEvent(.{ .kind = .pointer_move, .target = target, .x = state.cursor_x, .y = state.cursor_y }, state.now_ms) catch {};
    state.dirty = true;
}

fn onMouseButton(window: ?*glfw.Window, button: c_int, action: c_int, mods: c_int) callconv(.c) void {
    _ = mods;
    const state: *AppState = @ptrCast(@alignCast(window_viewer_getUserPointer(window) orelse return));
    if (button != glfw.MOUSE_BUTTON_LEFT) return;
    const target = state.hitTargetAt(state.cursor_x, state.cursor_y);
    const kind: viewport.InputKind = if (action == glfw.PRESS) .pointer_down else .pointer_up;
    state.viewer.viewer_core.processInputEvent(.{ .kind = kind, .target = target, .x = state.cursor_x, .y = state.cursor_y, .buttons = if (action == glfw.PRESS) 1 else 0 }, state.now_ms) catch {};
    state.drainClickUpdates();
    state.dirty = true;
}

fn onKey(window: ?*glfw.Window, key: c_int, scancode: c_int, action: c_int, mods: c_int) callconv(.c) void {
    _ = scancode;
    _ = mods;
    const state: *AppState = @ptrCast(@alignCast(window_viewer_getUserPointer(window) orelse return));
    if (key == glfw.KEY_ESCAPE and action == glfw.PRESS) {
        state.renderer.glfw_api.glfwSetWindowShouldClose(state.renderer.window, glfw.TRUE);
        return;
    }
    const phase: viewport.types.KeyPhase = if (action == glfw.RELEASE) .release else if (action == glfw.REPEAT) .repeat else .press;
    const name = keyName(key);
    state.viewer.viewer_core.processInputEvent(.{ .kind = .key, .phase = phase, .key_name = name }, state.now_ms) catch {};
    state.dirty = true;
}

fn keyName(key: c_int) []const u8 {
    return switch (key) {
        glfw.KEY_ENTER => "Enter",
        glfw.KEY_TAB => "Tab",
        glfw.KEY_BACKSPACE => "Backspace",
        glfw.KEY_SPACE => "Space",
        glfw.KEY_LEFT => "ArrowLeft",
        glfw.KEY_RIGHT => "ArrowRight",
        glfw.KEY_UP => "ArrowUp",
        glfw.KEY_DOWN => "ArrowDown",
        glfw.KEY_ESCAPE => "Escape",
        else => "Unknown",
    };
}

fn onScroll(window: ?*glfw.Window, xoffset: f64, yoffset: f64) callconv(.c) void {
    const state: *AppState = @ptrCast(@alignCast(window_viewer_getUserPointer(window) orelse return));
    const target = state.hitTargetAt(state.cursor_x, state.cursor_y);
    state.viewer.viewer_core.processInputEvent(.{ .kind = .scroll, .target = target, .scroll_top = @floatCast(yoffset * -10.0), .scroll_left = @floatCast(xoffset * -10.0) }, state.now_ms) catch {};
    state.dirty = true;
}

// GLFW's callbacks only carry a `?*Window`; user data is threaded through
// via glfwSetWindowUserPointer/glfwGetWindowUserPointer (see AppState doc
// comment). Small wrapper so callback bodies don't repeat the renderer
// indirection.
var g_renderer_for_userptr: ?*window_viewer.WindowRenderer = null;
fn window_viewer_getUserPointer(window: ?*glfw.Window) ?*anyopaque {
    const r = g_renderer_for_userptr orelse return null;
    return r.glfw_api.glfwGetWindowUserPointer(window);
}

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var args = try init.minimal.args.iterateAllocator(allocator);
    defer args.deinit();
    _ = args.next(); // argv[0]

    var max_frames: ?u64 = null;
    var screenshot_path: ?[]const u8 = null;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--frames")) {
            const n = args.next() orelse continue;
            max_frames = std.fmt.parseInt(u64, n, 10) catch null;
        } else if (std.mem.eql(u8, arg, "--screenshot")) {
            screenshot_path = args.next();
        }
    }

    if (!window_viewer.displayAvailable()) {
        var stderr_buffer: [512]u8 = undefined;
        var stderr_writer = std.Io.File.stderr().writer(viewport.platform.io(), &stderr_buffer);
        const stderr = &stderr_writer.interface;
        try stderr.print("viewport-window: no display reachable (DISPLAY/WAYLAND_DISPLAY unset, or libglfw.so.3 not loadable). See zig/CLAUDE.md's window section.\n", .{});
        try stderr.flush();
        std.process.exit(1);
    }

    var renderer = window_viewer.WindowRenderer.init(allocator, WIDTH, HEIGHT, "Viewport (windowed)") catch |err| {
        var stderr_buffer: [512]u8 = undefined;
        var stderr_writer = std.Io.File.stderr().writer(viewport.platform.io(), &stderr_buffer);
        const stderr = &stderr_writer.interface;
        try stderr.print("viewport-window: windowed surface unavailable ({s}). See zig/CLAUDE.md's window section.\n", .{@errorName(err)});
        try stderr.flush();
        std.process.exit(1);
    };
    defer renderer.deinit();

    var state = AppState{
        .allocator = allocator,
        .viewer = try viewport.Viewer.initWithTarget(allocator, .headless),
        .renderer = &renderer,
    };
    state.viewer.initEnv(.{ .display_width = WIDTH, .display_height = HEIGHT });
    defer state.viewer.deinit();
    defer if (state.layout_result) |*r| r.deinit(allocator);
    g_renderer_for_userptr = &renderer;
    renderer.glfw_api.glfwSetWindowUserPointer(renderer.window, &state);

    _ = renderer.glfw_api.glfwSetFramebufferSizeCallback(renderer.window, onFramebufferSize);
    _ = renderer.glfw_api.glfwSetCursorPosCallback(renderer.window, onCursorPos);
    _ = renderer.glfw_api.glfwSetMouseButtonCallback(renderer.window, onMouseButton);
    _ = renderer.glfw_api.glfwSetKeyCallback(renderer.window, onKey);
    _ = renderer.glfw_api.glfwSetScrollCallback(renderer.window, onScroll);

    // Subscribe to the click occurrence cell so writeCell actually emits
    // (see viewer_core.zig: writeCell only populates pending_cell_updates
    // for slots with an active subscription) — the demo binary is standing
    // in for a real "app process" that would SUBSCRIBE over the wire.
    try state.viewer.processMessage(.{ .subscribe = .{ .subscriptions = &.{
        .{ .slot = @intFromEnum(viewport.slots.InputCell.click) },
    } } });

    var buf: [32]u8 = undefined;
    var scratch: TreeScratch = undefined;
    const root = try buildTree(state.count, &buf, &scratch);
    try state.viewer.setTree(root);
    state.relayout();

    var scene_allocator: std.heap.ArenaAllocator = .init(allocator);
    defer scene_allocator.deinit();

    var stdout_buffer: [512]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(viewport.platform.io(), &stdout_buffer);
    const stdout = &stdout_writer.interface;
    try stdout.print("adapter: {s} {s} ({s}), backend={s}\n", .{ renderer.adapter_info.vendor, renderer.adapter_info.device, renderer.adapter_info.description, @tagName(renderer.backend) });
    try stdout.flush();

    while (!renderer.shouldClose()) {
        renderer.pollEvents();
        state.now_ms += 16;
        try state.viewer.viewer_core.tick(state.now_ms);
        state.drainClickUpdates();

        if (state.resized) {
            state.relayout();
            state.resized = false;
        }

        if (state.dirty) {
            _ = scene_allocator.reset(.retain_capacity);
            const frame_scratch = scene_allocator.allocator();
            var scene = try viewport.gpu_scene.buildScene(frame_scratch, &state.viewer.viewer_core, state.viewer.tree.root, &renderer.atlas);
            renderer.renderAndPresent(&scene, frame_scratch) catch |err| switch (err) {
                error.SurfaceOutdated, error.SurfaceLost => {
                    const size = renderer.framebufferSize();
                    renderer.resize(size.w, size.h);
                },
                else => return err,
            };
            state.dirty = false;
        }

        state.frame_count += 1;
        if (max_frames) |n| {
            if (state.frame_count >= n) break;
        }
    }

    if (screenshot_path) |path| {
        // Surface readback would need extra CopySrc usage on the swapchain
        // image (see module doc comment); instead render one headless
        // frame of the identical tree via the offscreen path and write
        // that PNG — same scene, same shared recordSceneDraws pipeline
        // code, just via gpu/wgpu_renderer.zig's Renderer instead of the
        // surface.
        var offscreen = viewport.gpu_wgpu_renderer.Renderer.init(allocator, renderer.width, renderer.height) catch |err| {
            var stderr_buffer: [512]u8 = undefined;
            var stderr_writer = std.Io.File.stderr().writer(viewport.platform.io(), &stderr_buffer);
            const stderr = &stderr_writer.interface;
            try stderr.print("viewport-window: --screenshot offscreen render unavailable ({s})\n", .{@errorName(err)});
            try stderr.flush();
            std.process.exit(1);
        };
        defer offscreen.deinit();

        var scene = try viewport.gpu_scene.buildScene(allocator, &state.viewer.viewer_core, state.viewer.tree.root, &offscreen.atlas);
        defer scene.deinit();
        const pixels = try offscreen.render(&scene);
        defer allocator.free(pixels);
        const png_bytes = try viewport.png.encodePng(allocator, renderer.width, renderer.height, pixels);
        defer allocator.free(png_bytes);

        try viewport.platform.writeFile(path, png_bytes);

        try stdout.print("Wrote {d}x{d} PNG ({d} bytes) to {s} (offscreen render of the on-screen tree; see --screenshot's doc comment)\n", .{ renderer.width, renderer.height, png_bytes.len, path });
        try stdout.flush();
    }

    try stdout.print("Exiting after {d} frames.\n", .{state.frame_count});
    try stdout.flush();
}
