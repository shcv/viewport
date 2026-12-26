//! An area that the app draws itself: blocks to move, with pan, zoom and undo.
//! The library supplies the pointer, gestures, keys and the drawing calls. What
//! a drag means is the app's.
const std = @import("std");
const vp = @import("viewport");
const w = vp.widgets;
const gallery = @import("gallery.zig");
const Ui = vp.ui.Ui;
const Node = vp.ui.Node;
const Rect = vp.ComputedLayout;
const Token = vp.slots.TokenSlot;

/// The size of the page that the blocks are on.
const PAGE = [2]f32{ 640, 400 };
const GRID = 20;

const Block = struct { name: gallery.Text, x: f64, y: f64, width: f64, height: f64, color: []const u8 };
const Blocks = [4]Block;

/// Block 0 is joined to 1, and so on.
const start: Blocks = .{
    .{ .name = .init("Input"), .x = 40, .y = 160, .width = 120, .height = 60, .color = "#3c8c5a" },
    .{ .name = .init("Filter"), .x = 240, .y = 60, .width = 120, .height = 60, .color = "#3264c8" },
    .{ .name = .init("Mixer"), .x = 280, .y = 240, .width = 120, .height = 80, .color = "#8250b4" },
    .{ .name = .init("Output"), .x = 480, .y = 160, .width = 120, .height = 60, .color = "#b4501e" },
};

pub const Drawing = struct {
    blocks: Blocks = start,
    selected: usize = 0,
    navigation: vp.Navigation = .{},
    grid: bool = true,
    share: f32 = 68,
    drag: ?Drag = null,
    history: [100]Blocks = undefined,
    /// How many steps there are, and how many of them are not undone.
    steps: usize = 0,
    done: usize = 0,
    /// The next change belongs to the last step.
    joined: bool = false,
    canvas: u32 = 0,
    /// Drawing by hand, on the page.
    pen: bool = false,
    ink: [4000]struct { at: [2]f32, first: bool } = undefined,
    inked: usize = 0,
    inking: bool = false,

    const Drag = struct {
        from: [2]f32,
        what: union(enum) { page: vp.Navigation, block: struct { index: usize, before: Blocks } },
    };

    // ── The data, and its history ─────────────────────────────────────

    /// Note how it was before a change.
    fn remember(d: *Drawing, before: *const Blocks) void {
        if (d.done == d.history.len) {
            std.mem.copyForwards(Blocks, d.history[0 .. d.done - 1], d.history[1..d.done]);
            d.done -= 1;
        }
        d.history[d.done] = before.*;
        d.done += 1;
        d.steps = d.done;
    }

    fn undo(d: *Drawing) void {
        if (d.done == 0) return;
        d.done -= 1;
        std.mem.swap(Blocks, &d.blocks, &d.history[d.done]);
        d.joined = false;
    }

    fn redo(d: *Drawing) void {
        if (d.done == d.steps) return;
        std.mem.swap(Blocks, &d.blocks, &d.history[d.done]);
        d.done += 1;
        d.joined = false;
    }

    fn place(b: *Block, x: f64, y: f64) void {
        b.x = std.math.clamp(x, 0, PAGE[0] - b.width);
        b.y = std.math.clamp(y, 0, PAGE[1] - b.height);
    }

    // ── From the page to the screen and back ──────────────────────────

    const Fit = struct {
        area: Rect,
        navigation: vp.Navigation,
        scale: f32,

        fn point(f: Fit, x: f64, y: f64) [2]f32 {
            return f.navigation.project(f.area, .{
                f.area.width / 2 + (@as(f32, @floatCast(x)) - PAGE[0] / 2) * f.scale,
                f.area.height / 2 + (@as(f32, @floatCast(y)) - PAGE[1] / 2) * f.scale,
            });
        }

        /// From the screen to the page.
        fn back(f: Fit, p: [2]f32) [2]f32 {
            const q = f.navigation.unproject(f.area, p);
            return .{ (q[0] - f.area.width / 2) / f.scale + PAGE[0] / 2, (q[1] - f.area.height / 2) / f.scale + PAGE[1] / 2 };
        }

        fn rect(f: Fit, b: *const Block) Rect {
            const corner = f.point(b.x, b.y);
            const by = f.scale * f.navigation.zoom;
            return .{ .x = corner[0], .y = corner[1], .width = @as(f32, @floatCast(b.width)) * by, .height = @as(f32, @floatCast(b.height)) * by };
        }
    };

    fn fit(d: *const Drawing, area: Rect) Fit {
        return .{ .area = area, .navigation = d.navigation, .scale = @max(0.01, @min((area.width - 24) / PAGE[0], (area.height - 24) / PAGE[1])) };
    }

    // ── The page ──────────────────────────────────────────────────────

    pub fn build(d: *Drawing, ui: *Ui) void {
        const stacked = ui.host.view.width < 760;
        _ = ui.begin("bar", .box, .{ .direction = .row, .wrap = true, .gap = 8, .@"align" = .center, .padding = .{ .sides = .{ 0, 0, 10, 0 } } });
        if (w.button(ui, "undo", .{ .label = "Undo", .icon = .undo, .icon_only = true, .disabled = d.done == 0, .action = "edit.undo", .shortcut = "mod+z" })) d.undo();
        if (w.button(ui, "redo", .{ .label = "Redo", .icon = .redo, .icon_only = true, .disabled = d.done == d.steps, .action = "edit.redo", .shortcut = "mod+shift+z" })) d.redo();
        if (w.button(ui, "out", .{ .label = "Zoom out", .icon = .minus, .icon_only = true })) d.zoom(ui, 0.8);
        if (w.button(ui, "in", .{ .label = "Zoom in", .icon = .plus, .icon_only = true })) d.zoom(ui, 1.25);
        if (w.button(ui, "fit", .{ .label = "Fit", .icon = .fit, .icon_only = true })) d.navigation.reset();
        if (w.checkbox(ui, "grid", .{ .label = "Grid", .checked = d.grid })) d.grid = !d.grid;
        if (w.checkbox(ui, "pen", .{ .label = "Pen", .checked = d.pen })) d.pen = !d.pen;
        if (d.inked > 0 and w.button(ui, "clear", .{ .label = "Clear" })) d.inked = 0;
        ui.end();

        const parts = ui.begin("parts", .box, .{ .flex = 1 });
        defer ui.end();
        ui.look(parts).direction = if (stacked) .column else .row;
        const area = ui.begin("drawing", .canvas, .{ .role = .img, .interactive = .focusable, .background = .token(Token.surface_raised) });
        ui.look(area).flex = d.share;
        area.props.name = "Blocks";
        area.props.description = "Drag a block, or move it with the arrow keys. Drag beside them to pan.";
        d.canvas = area.id;
        d.input(ui, area);
        ui.end();
        if (w.splitter(ui, "split", .{ .name = "Drawing and properties", .stacked = stacked, .percent = d.share, .min = 30, .max = 80 })) |v| d.share = v;
        const side = w.area(ui, "properties", 10);
        defer side.end();
        ui.look(side.node).flex = 100 - d.share;
        ui.look(side.node).padding = .{ .uniform = 12 };
        d.properties(ui);
    }

    fn properties(d: *Drawing, ui: *Ui) void {
        const b = &d.blocks[d.selected];
        // Each block has fields of its own, with their own Undo.
        ui.group(d.selected);
        defer ui.endGroup();
        var form = vp.forms.begin(ui, "block");
        form.row("Name", .{});
        const node = w.fieldNode(ui, "name", .{ .name = "", .value = b.name.get() });
        if (ui.edited(node)) |now| {
            if (!d.joined) d.remember(&d.blocks);
            d.joined = true;
            b.name.set(now);
        } else if (!ui.focused(node) and ui.host.viewer.core.focus_node != d.canvas) d.joined = false;
        form.endRow();
        for ([_][]const u8{ "Left", "Top" }, [_]f64{ b.x, b.y }, [_]f64{ PAGE[0] - b.width, PAGE[1] - b.height }, 0..) |name, value, max, i| {
            form.row(name, .{});
            if (w.number(ui, name, .{ .name = "", .value = value, .max = max, .min = 0, .step = GRID })) |v| {
                d.remember(&d.blocks);
                if (i == 0) b.x = v else b.y = v;
            }
            form.endRow();
        }
        _ = form.finish(false);
    }

    fn zoom(d: *Drawing, ui: *Ui, by: f32) void {
        const box = boundsOf(ui, d.canvas) orelse return;
        d.navigation.change(box, vp.Navigation.center(box), .{ 0, 0 }, by);
    }

    fn input(d: *Drawing, ui: *Ui, node: *const Node) void {
        const box = boundsOf(ui, node.id) orelse return;
        const p = [2]f32{ ui.host.pointer[0] - box.x, ui.host.pointer[1] - box.y };
        if (d.pen) {
            const f = d.fit(box);
            for (ui.stroke(node, .{}), 0..) |to, i| if (d.inked < d.ink.len) {
                d.ink[d.inked] = .{ .at = f.back(to.at), .first = i == 0 and !d.inking };
                d.inked += 1;
                d.inking = true;
            };
            if (!ui.held(node)) d.inking = false;
        }
        const by = if (d.pen) null else ui.dragged(node);
        if (d.drag) |*drag| {
            if (by) |to| d.dragTo(box, drag, to);
            if (ui.pressed(node, "Escape")) {
                ui.release();
                d.stop(false);
            } else if (!ui.held(node)) d.stop(by != null) else return;
            return ui.refresh();
        }
        if (by) |to| if (to[0] == 0 and to[1] == 0) {
            const hit = d.at(box, p);
            if (hit) |i| d.selected = i;
            d.drag = .{ .from = p, .what = if (hit) |i| .{ .block = .{ .index = i, .before = d.blocks } } else .{ .page = d.navigation } };
            return;
        };
        if (ui.wheel(node)) |turn| d.navigation.change(box, p, .{ 0, 0 }, @exp(std.math.clamp(-turn[1] * 0.0015, -3, 3)));
        if (ui.pinched(node)) |now| d.navigation.change(box, now.at, now.by, now.zoom);
        // The blocks as assistive technology sees them.
        for (0..d.blocks.len) |i| if (ui.chosen(ui.host.objectId(node.id, i) catch 0)) {
            d.selected = i;
            ui.focus(node);
        };
        if (ui.pressed(node, "Home")) d.navigation.reset();
        const move: [2]f64 = if (ui.pressed(node, "ArrowLeft")) .{ -GRID, 0 } else if (ui.pressed(node, "ArrowRight")) .{ GRID, 0 } else if (ui.pressed(node, "ArrowUp")) .{ 0, -GRID } else if (ui.pressed(node, "ArrowDown")) .{ 0, GRID } else return;
        // Holding the key down is one step for Undo.
        if (!ui.repeated() or !d.joined) d.remember(&d.blocks);
        d.joined = true;
        const b = &d.blocks[d.selected];
        place(b, b.x + move[0], b.y + move[1]);
    }

    fn at(d: *const Drawing, box: Rect, p: [2]f32) ?usize {
        const f = d.fit(box);
        var i = d.blocks.len;
        while (i > 0) {
            i -= 1;
            const r = f.rect(&d.blocks[i]);
            if (p[0] >= r.x and p[0] < r.x + r.width and p[1] >= r.y and p[1] < r.y + r.height) return i;
        }
        return null;
    }

    fn dragTo(d: *Drawing, box: Rect, drag: *const Drag, by: [2]f32) void {
        switch (drag.what) {
            .page => |from| {
                d.navigation = from;
                d.navigation.change(box, drag.from, by, 1);
            },
            .block => |x| {
                const f = d.fit(box);
                const old = &x.before[x.index];
                const per = f.scale * d.navigation.zoom;
                place(&d.blocks[x.index], @round(old.x + by[0] / per), @round(old.y + by[1] / per));
            },
        }
    }

    /// A whole drag is one step for Undo.
    fn stop(d: *Drawing, keep: bool) void {
        const drag = d.drag orelse return;
        d.drag = null;
        switch (drag.what) {
            .page => |from| if (!keep) {
                d.navigation = from;
            },
            .block => |x| {
                const now = d.blocks[x.index];
                if (!keep) d.blocks = x.before else if (now.x != x.before[x.index].x or now.y != x.before[x.index].y) d.remember(&x.before);
                d.joined = false;
            },
        }
    }

    // ── Drawing, after the frame is laid out ──────────────────────────

    pub fn draw(d: *const Drawing, host: *vp.ui.Host) !void {
        const frame = &host.frame.?;
        const area = vp.Surface.get(&frame.tree, d.canvas) orelse return;
        const f = d.fit(area.bounds);
        const corner = f.point(0, 0);
        const by = f.scale * d.navigation.zoom;
        try area.draw(.box, .{ .x = corner[0], .y = corner[1], .width = PAGE[0] * by, .height = PAGE[1] * by }, .{ .background = .token(Token.surface), .border = .{ .width = .{ .uniform = 1 }, .color = .token(Token.border) } });
        if (d.grid) {
            var x: f32 = GRID;
            while (x < PAGE[0]) : (x += GRID) try area.line(f.point(x, 0), f.point(x, PAGE[1]), 0.5, .token(Token.border));
            var y: f32 = GRID;
            while (y < PAGE[1]) : (y += GRID) try area.line(f.point(0, y), f.point(PAGE[0], y), 0.5, .token(Token.border));
        }
        for (d.blocks[0 .. d.blocks.len - 1], d.blocks[1..]) |*a, *b| {
            try area.line(f.point(a.x + a.width / 2, a.y + a.height / 2), f.point(b.x + b.width / 2, b.y + b.height / 2), 2, .token(Token.text_secondary));
        }
        for (&d.blocks, 0..) |*b, i| {
            const r = f.rect(b);
            const on = i == d.selected;
            try area.draw(.box, r, .{ .background = .{ .literal = b.color }, .border_radius = 6, .border = .{ .width = .{ .uniform = if (on) 3 else 1 }, .color = if (on) .token(Token.focus_ring) else .token(Token.border) } });
            try area.draw(.text, .{ .x = r.x + 10, .y = r.y + 8, .width = @max(0, r.width - 20), .height = 20 }, .{ .content = b.name.get(), .color = .{ .literal = "#ffffff" }, .text_overflow = .ellipsis });
        }
        for (d.ink[0..d.inked], 0..) |p, i| {
            const from = if (p.first) p.at else d.ink[i - 1].at;
            try area.line(f.point(from[0], from[1]), f.point(p.at[0], p.at[1]), 3 * by, .token(Token.accent));
        }
        for (&d.blocks, 0..) |*b, i| {
            const about = try std.fmt.allocPrint(frame.arena, "{d:.0} from the left, {d:.0} from the top", .{ b.x, b.y });
            // Dragging starts on the area, which knows what is on top.
            try area.object(try host.objectId(d.canvas, i), f.rect(b), .{ .name = if (b.name.len > 0) b.name.get() else "Unnamed", .role = .button, .toggle = true, .description = about, .states = vp.ui.states(.{ .selected = i == d.selected }), .hit_test = false });
        }
    }
};

test "undo and redo go back and forth, and a new change ends the redo" {
    const t = std.testing;
    var d: Drawing = .{};
    for (0..3) |i| {
        d.remember(&d.blocks);
        d.blocks[0].x = @floatFromInt(i);
    }
    d.undo();
    d.undo();
    try t.expectEqual(0, d.blocks[0].x);
    d.redo();
    try t.expectEqual(1, d.blocks[0].x);
    d.remember(&d.blocks);
    d.blocks[0].x = 9;
    d.redo();
    try t.expectEqual(9, d.blocks[0].x);
    for (0..200) |_| d.undo();
    try t.expectEqual(start[0].x, d.blocks[0].x);
}

fn boundsOf(ui: *Ui, id: u32) ?Rect {
    return if (ui.host.frame) |*f| f.bounds(id) else null;
}
