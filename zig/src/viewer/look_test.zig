//! Properties of layout, drawing and input, each through a whole frame.
const std = @import("std");
const t = std.testing;
const types = @import("../core/types.zig");
const VNode = types.VNode;
const embedded = @import("embedded.zig");
const layout = @import("layout.zig");

const Screen = struct {
    viewer: embedded.Viewer,
    arena: std.heap.ArenaAllocator,

    fn init() !Screen {
        return .{ .viewer = try .init(t.allocator), .arena = .init(t.allocator) };
    }

    fn deinit(s: *Screen) void {
        s.viewer.deinit();
        s.arena.deinit();
    }

    fn show(s: *Screen, width: f32, root: VNode) !embedded.Frame {
        var f = s.viewer.begin(s.arena.allocator(), null, width, 200);
        try f.layoutRoot(root);
        try f.router(0).reconcile();
        return f;
    }
};

fn at(f: *const embedded.Frame, id: u32) types.ComputedLayout {
    return f.tree.node_index.get(id).?.computed_layout.?;
}

fn box(id: u32, w: f32, h: f32) VNode {
    return .{ .id = id, .node_type = .box, .props = .{ .width = .{ .number = w }, .height = .{ .number = h } }, .children = &.{} };
}

test "a row wraps like words, and its parent makes room" {
    var s = try Screen.init();
    defer s.deinit();
    var kids = [_]VNode{ box(10, 40, 10), box(11, 40, 20), box(12, 40, 10), box(13, 30, 10) };
    kids[3].props.width = null;
    kids[3].props.min_width = 30;
    kids[3].props.flex = 1;
    var outer = [_]VNode{
        .{ .id = 2, .node_type = .box, .props = .{ .direction = .row, .wrap = true, .gap = 5 }, .children = &kids },
        box(3, 10, 10),
    };
    const root: VNode = .{ .id = 1, .node_type = .box, .props = .{}, .children = &outer };
    var f = try s.show(100, root);
    try t.expectEqual(0, at(&f, 11).y);
    try t.expectEqual([2]f32{ 0, 25 }, .{ at(&f, 12).x, at(&f, 12).y });
    // What grows takes the rest of its own line.
    try t.expectEqual([3]f32{ 45, 25, 55 }, .{ at(&f, 13).x, at(&f, 13).y, at(&f, 13).width });
    try t.expectEqual(35, at(&f, 3).y);
    f = try s.show(400, root);
    try t.expectEqual(0, at(&f, 13).y);
    try t.expectEqual(20, at(&f, 3).y);
    // A child wider than the row has a line of its own.
    f = try s.show(30, root);
    try t.expectEqual(55, at(&f, 13).y);
}

test "height rules see a wrapped row's lines" {
    var s = try Screen.init();
    defer s.deinit();
    var kids = [_]VNode{ box(10, 40, 10), box(11, 40, 10), box(12, 40, 10) };
    var outer = [_]VNode{
        .{ .id = 2, .node_type = .box, .props = .{ .direction = .row, .wrap = true, .gap = 5, .width = .{ .number = 90 } }, .children = &kids },
        .{ .id = 3, .node_type = .box, .props = .{ .rules = &.{.{ .axis = .height, .bound = .equal, .source = .{ .height_of = 2 } }} }, .children = &.{} },
    };
    const f = try s.show(200, .{ .id = 1, .node_type = .box, .props = .{ .direction = .row, .@"align" = .start }, .children = &outer });
    try t.expectEqual(25, at(&f, 2).height);
    try t.expectEqual(25, at(&f, 3).height);
}

test "baseline lines up the first line of text at any size and depth" {
    var s = try Screen.init();
    defer s.deinit();
    var inner = [_]VNode{.{ .id = 12, .node_type = .text, .props = .{ .content = "b" }, .children = &.{} }};
    var kids = [_]VNode{
        .{ .id = 10, .node_type = .text, .props = .{ .content = "A", .size = 36 }, .children = &.{} },
        .{ .id = 11, .node_type = .box, .props = .{ .padding = .{ .uniform = 6 } }, .children = &inner },
        .{ .id = 13, .node_type = .input, .props = .{ .value = "c" }, .children = &.{} },
    };
    var rows = [_]VNode{.{ .id = 2, .node_type = .box, .props = .{ .direction = .row, .@"align" = .baseline }, .children = &kids }};
    const f = try s.show(300, .{ .id = 1, .node_type = .box, .props = .{}, .children = &rows });
    const font = @import("font.zig");
    const down = font.ASCENT_PAD + @as(f32, font.GLYPH_H);
    const line = at(&f, 10).y + down * layout.scaleFor(36);
    try t.expectEqual(line, at(&f, 12).y + down * layout.scaleFor(null));
    try t.expectEqual(line, at(&f, 13).y + layout.inputTextTop(f.tree.node_index.get(13).?) + down * layout.scaleFor(null));
    for ([_]u32{ 10, 11, 13 }) |id| try t.expect(at(&f, id).y + at(&f, id).height <= at(&f, 2).y + at(&f, 2).height);
}

test "a border takes room only on the sides that have one" {
    var s = try Screen.init();
    defer s.deinit();
    var kids = [_]VNode{box(10, 10, 10)};
    var f = try s.show(100, .{ .id = 1, .node_type = .box, .props = .{ .border = .{ .width = .{ .sides = .{ 0, 0, 2, 3 } }, .color = .{ .literal = "#ff0000" } } }, .children = &kids });
    try t.expectEqual([2]f32{ 3, 0 }, .{ at(&f, 10).x, at(&f, 10).y });
    const list = try f.drawList(1);
    try t.expectEqual(2, list.rect_count);
    try t.expectEqual([4]f32{ 0, 198, 100, 2 }, list.rects[0].rect);
    try t.expectEqual([4]f32{ 0, 0, 3, 198 }, list.rects[1].rect);
}

test "scroll areas move sideways, and their bars show the part on screen" {
    var s = try Screen.init();
    defer s.deinit();
    var kids = [_]VNode{box(10, 400, 100)};
    var root: VNode = .{ .id = 1, .node_type = .scroll, .props = .{ .scroll_left = 150 }, .children = &kids };
    var f = try s.show(100, root);
    try t.expectEqual([2]f32{ -150, 400 }, .{ at(&f, 10).x, at(&f, 10).width });
    var bars = layout.scrollBars(f.tree.root.?);
    try t.expect(bars[0] == null);
    // Halfway along.
    try t.expectEqual(50, bars[1].?.x + bars[1].?.width / 2);
    // Only 100 units near the middle of a long list are built.
    root.props = .{ .scroll_top = 0, .extent = .{ .height = 10_200, .y = 5000 } };
    f = try s.show(100, root);
    bars = layout.scrollBars(f.tree.root.?);
    try t.expectEqual(100, bars[0].?.y + bars[0].?.height / 2);
    const list = try f.drawList(1);
    try t.expectEqual([4]f32{ bars[0].?.x, bars[0].?.y, bars[0].?.width, bars[0].?.height }, list.rects[0].rect);
    kids[0] = box(10, 50, 200);
    root.props = .{};
    f = try s.show(100, root);
    for (layout.scrollBars(f.tree.root.?)) |bar| try t.expect(bar == null);
}

test "a shadow lies under its box and reaches past it" {
    var s = try Screen.init();
    defer s.deinit();
    var kids = [_]VNode{box(10, 40, 40)};
    kids[0].props.background = .{ .literal = "#ffffff" };
    kids[0].props.shadow = .{ .y = 4, .blur = 8 };
    const f = try s.show(100, .{ .id = 1, .node_type = .box, .props = .{ .padding = .{ .uniform = 20 } }, .children = &kids });
    const list = try f.drawList(2);
    try t.expectEqual(2, list.rect_count);
    try t.expectEqual([4]f32{ 40, 48, 80, 80 }, list.rects[0].rect);
    try t.expectEqual(-16, list.rects[0].style[1]);
    var fb = try @import("raster.zig").Framebuffer.init(t.allocator, 100, 100);
    defer fb.deinit();
    fb.clear(.{ .r = 255, .g = 255, .b = 255 });
    fb.fillShadow(20, 24, 40, 40, 0, 8, .{ .a = 0.5 });
    const row = struct {
        fn red(b: anytype, x: usize) u8 {
            return b.data[(44 * 100 + x) * 4];
        }
    };
    try t.expectEqual(255, row.red(&fb, 11));
    try t.expect(row.red(&fb, 16) > row.red(&fb, 20) and row.red(&fb, 20) > row.red(&fb, 26));
    try t.expectApproxEqAbs(@as(f32, 128), @as(f32, @floatFromInt(row.red(&fb, 40))), 1);
}

test "a password shows dots, keeps its value and stops at its limit" {
    var s = try Screen.init();
    defer s.deinit();
    var kids = [_]VNode{.{ .id = 10, .node_type = .input, .props = .{ .value = "é b", .flags = .{ .secret = true }, .max_length = 5, .interactive = .focusable }, .children = &.{} }};
    const f = try s.show(200, .{ .id = 1, .node_type = .box, .props = .{}, .children = &kids });
    const r = f.router(0);
    try r.focus(10, false);
    const ed = &s.viewer.core.editor.?;
    const node = f.tree.node_index.get(10).?;
    const view = try @import("field.zig").View.build(f.arena, node, null, ed);
    try t.expectEqualStrings("***", view.lines[0].shown());
    try t.expectEqualStrings("é b", view.lines[0].value);
    // The second dot starts after the two bytes of é.
    try t.expectEqual(2, view.lines[0].hit(view.lines[0].spans[1].leading));
    try t.expectEqual(4, view.lines[0].wordAt(1).caret);
    _ = try r.dispatch(.{ .text = .{ .value = "日本語", .source = .paste } });
    try t.expectEqualStrings("é b日本", node.props.value.?);
    _ = try r.dispatch(.{ .text = .{ .value = "x" } });
    try t.expectEqualStrings("é b日本", node.props.value.?);
    // Typing over a selection has room for as much as it replaces.
    ed.select(0, 2);
    _ = try r.dispatch(.{ .text = .{ .value = "xy" } });
    try t.expectEqualStrings("x b日本", node.props.value.?);
    _ = try r.dispatch(.{ .input = .{ .kind = .value_change, .target = 10, .value = "1234567" } });
    try t.expectEqualStrings("12345", node.props.value.?);
    const projected = try @import("../core/text_projection.zig").textProjection(f.arena, &f.tree);
    try t.expect(std.mem.indexOf(u8, projected, "12345") == null and std.mem.indexOf(u8, projected, "*****") != null);
    const state = try std.json.Stringify.valueAlloc(f.arena, try f.snapshot(), .{});
    try t.expect(std.mem.indexOf(u8, state, "\"secret\":true") != null);
}

test "the pointer follows the element under it, or what the app asks for" {
    var s = try Screen.init();
    defer s.deinit();
    var inner = [_]VNode{box(11, 20, 20)};
    var kids = [_]VNode{
        box(10, 40, 40),
        .{ .id = 12, .node_type = .input, .props = .{ .value = "x", .interactive = .focusable }, .children = &.{} },
        box(13, 40, 40),
    };
    kids[0].props.cursor = .nwse_resize;
    kids[0].children = &inner;
    kids[2].props.interactive = .clickable;
    const f = try s.show(200, .{ .id = 1, .node_type = .box, .props = .{ .@"align" = .start }, .children = &kids });
    const r = f.router(0);
    try t.expectEqual(types.Cursor.default, r.cursor());
    for ([_]struct { u32, []const u8 }{ .{ 10, "nwse-resize" }, .{ 11, "nwse-resize" }, .{ 12, "text" }, .{ 13, "pointer" } }) |case| {
        const b = at(&f, case[0]);
        _ = try r.dispatch(.{ .input = .{ .kind = .pointer_move, .x = b.x + 5, .y = b.y + 5 } });
        try t.expectEqualStrings(case[1], r.cursor().name());
    }
    _ = try r.dispatch(.{ .input = .{ .kind = .pointer_move, .x = 190, .y = 5 } });
    try t.expectEqual(types.Cursor.default, r.cursor());
}
