//! A very different look for the whole gallery, without a change to the
//! library: other colors, and a pass over everything that was built. It is a
//! test of what an app can restyle, and not yet the way to do it.
const std = @import("std");
const vp = @import("viewport");
const Ui = vp.ui.Ui;
const Node = vp.ui.Node;
const Token = vp.slots.TokenSlot;
const Value = vp.expr.CellValue;

const PINK = "#ff2e88";
/// Of the app's slots, one that no control uses.
const GLOW = 900;

const colors = [_]struct { Token, []const u8 }{
    .{ .surface, "#070912" },        .{ .surface_raised, "#0f1424" }, .{ .text_primary, "#d5f7ff" },
    .{ .text_secondary, "#7f95bd" }, .{ .border, "#28406b" },         .{ .accent, "#00e5ff" },
    .{ .error_token, PINK },         .{ .text_on_accent, "#04101a" }, .{ .focus_ring, "#fff04d" },
};

/// Set or take away the colors.
pub fn turn(ui: *Ui, on: bool) !void {
    const core = &ui.host.viewer.core;
    for (colors) |c| {
        var changed = try core.setUserOverride(@intFromEnum(c[0]), if (on) .{ .string = c[1] } else null);
        changed.deinit();
    }
    var glow = [_]vp.expr.CompoundEntry{
        .{ .state = "disabled", .value = .{ .string = "#00e5ff00" } },
        .{ .state = "hover", .value = .{ .string = "#00e5ffb0" } },
        .{ .state = "default", .value = .{ .string = "#00e5ff38" } },
    };
    _ = try core.handleDefine(GLOW, .{ .cell = .{ .compound = .{ .entries = &glow } } });
}

/// After everything is built.
pub fn apply(ui: *Ui, app: *Node) void {
    page(ui, app);
    var it = ui.index.valueIterator();
    while (it.next()) |n| restyle(ui, n.*);
}

fn restyle(ui: *Ui, node: *Node) void {
    const children = node.children.items;
    switch (node.props.role orelse return) {
        .button => {
            cut(ui, node, 9);
            for (children) |child| capitals(ui, child);
        },
        .tab => {
            // The chosen one leans, with a line under it.
            const size = ui.size(node);
            var path = ui.outline();
            path.polygon(&.{ .{ 8, 0 }, .{ size[0], 0 }, .{ size[0] - 8, size[1] }, .{ 0, size[1] } });
            ui.shape(node, &path, null);
            for (children) |child| capitals(ui, child);
        },
        .textbox => cut(ui, node, 6),
        .combobox => cut(ui, node, 6),
        .checkbox, .radio => if (children.len > 0) {
            const mark = children[0];
            var path = ui.outline();
            if (node.props.role == .radio) path.polygon(&.{ .{ 9, 0 }, .{ 18, 9 }, .{ 9, 18 }, .{ 0, 9 } }) else path.polygon(&.{ .{ 5, 0 }, .{ 18, 0 }, .{ 18, 13 }, .{ 13, 18 }, .{ 0, 18 }, .{ 0, 5 } });
            ui.shape(mark, &path, .{ 18, 18 });
            if (node.props.role == .radio and mark.children.items.len > 0) {
                var dot = ui.outline();
                dot.polygon(&.{ .{ 5, 0 }, .{ 10, 5 }, .{ 5, 10 }, .{ 0, 5 } });
                ui.shape(mark.children.items[0], &dot, .{ 10, 10 });
            }
        },
        .slider => if (children.len == 3) {
            const whole = ui.size(node)[0];
            for ([_]*Node{ children[0], children[2] }) |part| {
                const long = @max(0, (whole - 18) * (part.look.flex orelse 0));
                ui.look(part).height = .{ .number = 10 };
                var path = ui.outline();
                var x: f32 = 0;
                while (x + 4 <= long) : (x += 7) path.rect(x, 0, 4, 10);
                if (x > 0) ui.shape(part, &path, null) else ui.look(part).background = null;
            }
            var path = ui.outline();
            path.polygon(&.{ .{ 6, 0 }, .{ 14, 0 }, .{ 12, 18 }, .{ 4, 18 } });
            ui.shape(children[1], &path, .{ 18, 18 });
            ui.look(children[1]).background = .token(Token.accent);
        },
        .dialog, .menu, .listbox => {
            const look = ui.look(node);
            look.border_radius = 0;
            look.border = .{ .width = .{ .uniform = 1 }, .color = .token(Token.accent) };
            look.shadow = .{ .blur = 26, .color = .{ .slot = GLOW } };
        },
        .heading => {
            capitals(ui, node);
            ui.look(node).color = .{ .literal = PINK };
        },
        .columnheader => for (children) |child| capitals(ui, child),
        else => {},
    }
}

/// Lines behind everything.
fn page(ui: *Ui, node: *Node) void {
    const w = ui.host.view.width;
    const h = ui.host.view.height;
    var path = ui.outline();
    path.rect(0, 0, w, h);
    var x: f32 = 32;
    while (x < w) : (x += 32) {
        path.move(x, 0);
        path.line(x, h);
    }
    var y: f32 = 32;
    while (y < h) : (y += 32) {
        path.move(0, y);
        path.line(w, y);
    }
    ui.shape(node, &path, null);
    ui.look(node).border = .{ .width = .{ .uniform = 1 }, .color = .{ .literal = "#00e5ff14" } };
}

/// Two corners less.
fn cut(ui: *Ui, node: *Node, by: f32) void {
    const size = ui.size(node);
    if (size[0] < 2 * by or size[1] < 2 * by) return;
    var path = ui.outline();
    path.polygon(&.{ .{ by, 0 }, .{ size[0], 0 }, .{ size[0], size[1] - by }, .{ size[0] - by, size[1] }, .{ 0, size[1] }, .{ 0, by } });
    ui.shape(node, &path, null);
}

/// What it says to screen readers is the name of the control, which stays.
fn capitals(ui: *Ui, node: *Node) void {
    if (node.node_type != .text) return;
    const s = node.props.content orelse return;
    if (node.props.name == null) node.props.name = s;
    node.props.content = std.ascii.allocUpperString(ui.arena, s) catch |err| return ui.fail(err);
    ui.look(node).weight = .bold;
}
