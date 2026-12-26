//! A very different look for the whole gallery: other colors, a style of its
//! own for the standard controls, and outlines where a look is not enough.
//! Nothing here knows how a control works.
const std = @import("std");
const vp = @import("viewport");
const Ui = vp.ui.Ui;
const Node = vp.ui.Node;
const Token = vp.slots.TokenSlot;
const Part = vp.style.Part;

const PINK = "#ff2e88";

pub const colors = [_]vp.embedded.Viewer.Colors.Color{
    .{ .surface, "#070912" },        .{ .surface_raised, "#0f1424" }, .{ .text_primary, "#d5f7ff" },
    .{ .text_secondary, "#7f95bd" }, .{ .border, "#28406b" },         .{ .accent, "#00e5ff" },
    .{ .error_token, PINK },         .{ .text_on_accent, "#04101a" }, .{ .focus_ring, "#fff04d" },
};

pub const style: vp.style.Style = style: {
    var s = vp.style.Style.make(.{ .corner = 0, .sheet_corner = 0, .shadow = .{ .blur = 26, .color = .{ .literal = "#00e5ff66" } } });
    s.finish = finish;
    // Two corners less.
    for ([_]Part{ .button, .primary, .flat, .color, .field, .select, .dialog, .check_mark, .check_mark_on }) |part| {
        s.look(part).corners = .{ .top_left = .cut, .top_right = .square, .bottom_right = .cut, .bottom_left = .square };
        s.look(part).border_radius = switch (part) {
            .dialog => 18,
            .field, .select => 6,
            .check_mark, .check_mark_on => 5,
            else => 9,
        };
    }
    s.look(.primary).shadow = .{ .blur = 12, .color = .{ .literal = "#00e5ff70" } };
    s.look(.tab).shadow = .{ .blur = 9, .color = vp.style.tint(.item) };
    s.look(.slider_handle).shadow = .{ .blur = 8, .color = .{ .literal = "#00e5ff70" } };
    s.look(.heading).color = .{ .literal = PINK };
    for ([_]Part{ .button_label, .primary_label, .flat_label, .tab_label, .table_heading }) |part| s.look(part).weight = .bold;
    for ([_]Part{ .menu, .dialog, .panel, .tooltip }) |part| s.look(part).border = .{ .width = .{ .uniform = 1 }, .color = .token(Token.accent) };
    for ([_]Part{ .slider_done, .slider_rest }) |part| s.look(part).height = .{ .number = 10 };
    s.look(.slider_handle).background = .token(Token.accent);
    break :style s;
};

fn finish(ui: *Ui, node: *Node, part: Part) void {
    switch (part) {
        .tab => {
            const size = ui.size(node);
            outline(ui, node, &.{ .{ 8, 0 }, .{ size[0], 0 }, .{ size[0] - 8, size[1] }, .{ 0, size[1] } }, null);
        },
        .radio_mark => outline(ui, node, &.{ .{ 9, 0 }, .{ 18, 9 }, .{ 9, 18 }, .{ 0, 9 } }, .{ 18, 18 }),
        .radio_dot => outline(ui, node, &.{ .{ 5, 0 }, .{ 10, 5 }, .{ 5, 10 }, .{ 0, 5 } }, .{ 10, 10 }),
        .slider_handle => outline(ui, node, &.{ .{ 6, 0 }, .{ 14, 0 }, .{ 12, 18 }, .{ 4, 18 } }, .{ 18, 18 }),
        .slider_done, .slider_rest => {
            var path = ui.outline();
            var x: f32 = 0;
            while (x + 4 <= ui.size(node)[0]) : (x += 7) path.rect(x, 0, 4, 10);
            if (x > 0) ui.shape(node, &path, null);
        },
        .heading, .button_label, .primary_label, .flat_label, .tab_label, .table_heading => {
            // Screen readers get it as it was.
            const s = node.props.content orelse return;
            node.props.name = s;
            node.props.content = std.ascii.allocUpperString(ui.arena, s) catch |err| return ui.fail(err);
        },
        else => {},
    }
}

/// Lines behind everything.
pub fn grid(ui: *Ui, node: *Node) void {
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

fn outline(ui: *Ui, node: *Node, points: []const [2]f32, drawn_for: ?[2]f32) void {
    var path = ui.outline();
    path.polygon(points);
    ui.shape(node, &path, drawn_for);
}
