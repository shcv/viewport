//! A reusable app-side modal. The dialog owns its interaction state. Its
//! content, footer and returned focus target belong to the app. The frame
//! isolates pointer events, keyboard traversal and accessibility together.
const std = @import("std");
const controls = @import("controls.zig");
const types = @import("../core/types.zig");
const slots = @import("../core/slots.zig");
const layout = @import("../viewer/layout.zig");
const embedded = @import("../viewer/embedded.zig");
const tree = @import("../core/tree.zig");
const VNode = types.VNode;
const Token = slots.TokenSlot;
const Rect = types.ComputedLayout;

pub const Dialog = struct {
    /// Reserve id through id+9, plus IDs for your controls.
    id: u32,
    name: []const u8,
    visible: bool = false,
    previous: ?u32 = null,
    offset: f32 = 0,
    max_scroll: f32 = 0,

    pub fn open(self: *Dialog, focused: ?u32) void {
        if (self.visible) return;
        self.previous = focused;
        self.offset = 0;
        self.visible = true;
    }

    /// Pass the returned ID to Router.focus after rebuilding the frame.
    pub fn close(self: *Dialog) ?u32 {
        self.visible = false;
        return self.previous;
    }

    pub fn scroll(self: *Dialog, delta: f32) void {
        self.offset = std.math.clamp(self.offset + delta, 0, self.max_scroll);
    }

    pub fn closeButton(self: Dialog) u32 {
        return self.id + 4;
    }

    pub fn contains(self: Dialog, frame: *const embedded.Frame, x: f32, y: f32) bool {
        const r = frame.bounds(self.id) orelse return false;
        return x >= r.x and y >= r.y and x < r.x + r.width and y < r.y + r.height;
    }

    pub const Options = struct {
        width: f32 = 420,
        body: []const VNode,
        footer: []const VNode = &.{},
        gap: f32 = 12,
        close_action: ?[]const u8 = null,
    };

    pub fn present(self: *Dialog, f: *embedded.Frame, c: controls.Controls, opts: Options) !void {
        if (!self.visible) return;
        const a = f.arena;
        const id = self.id;
        const margin: f32 = if (f.size.width < 420 or f.size.height < 450) 10 else 24;
        const w = @max(0, @min(opts.width, f.size.width - 2 * margin));
        const max_h = @max(0, f.size.height - 2 * margin);
        const pad: f32 = if (w < 390) 14 else 20;
        const title: VNode = .{ .id = id + 3, .node_type = .text, .props = .{
            .content = self.name,
            .face = "heading",
            .weight = .bold,
            .role = .heading,
            .text_overflow = .ellipsis,
            .flex = 1,
            .color = .token(Token.text_primary),
        }, .children = &.{} };
        var close_button = try c.button(self.closeButton(), .{ .label = "Close", .icon = .close, .icon_only = true, .action = opts.close_action });
        close_button.props.border = null;
        close_button.props.background = c.color(.item);
        const header: VNode = .{ .id = id + 2, .node_type = .box, .props = .{
            .direction = .row,
            .@"align" = .center,
            .gap = 8,
            .min_height = 34,
        }, .children = try a.dupe(VNode, &.{ title, close_button }) };
        var body: VNode = .{ .id = id + 6, .node_type = .scroll, .props = .{
            .direction = .column,
            .gap = opts.gap,
            .padding = .{ .uniform = 4 },
            .flex = 1,
        }, .children = try a.dupe(VNode, opts.body) };
        const foot: VNode = .{ .id = id + 7, .node_type = .box, .props = .{
            .direction = .row,
            .@"align" = .center,
            .justify = .end,
            .gap = 8,
        }, .children = try a.dupe(VNode, opts.footer) };
        const children = try a.dupe(VNode, &.{ header, body, foot });
        const root: VNode = .{ .id = id, .node_type = .box, .props = .{
            .direction = .column,
            .role = .dialog,
            .name = self.name,
            .background = .token(Token.surface_raised),
            .gap = 12,
            .padding = .{ .uniform = pad },
            .border_radius = 12,
            .border = .{ .width = .{ .uniform = 1 }, .color = .token(Token.border) },
        }, .children = if (opts.footer.len == 0) children[0..2] else children };
        // Measure the actual children at the current font settings. Header
        // and actions remain reachable when only the body can fit partially.
        var sample = tree.createRenderTree(a);
        try tree.setTreeRoot(&sample, root);
        var engine = layout.LayoutEngine.init(a);
        engine.setTextStack(f.stack);
        const measured = try engine.measure(sample.root.?, w, max_h);
        const h = @min(max_h, @ceil(measured.h));
        self.max_scroll = @max(0, @ceil(measured.h) - h);
        self.scroll(0);
        body.props.scroll_top = self.offset;
        children[1] = body;
        try f.overlay(.{ .id = id + 1, .node_type = .box, .props = .{ .background = .{ .literal = "#10172566" } }, .children = &.{} }, f.size, false);
        const box: Rect = .{ .x = @round((f.size.width - w) / 2), .y = @round((f.size.height - h) / 2), .width = w, .height = h };
        try f.overlay(root, box, true);
    }

    /// Call after keyboard traversal. A changed offset needs a new layout.
    pub fn reveal(self: *Dialog, f: *const embedded.Frame, focus: ?u32) bool {
        if (!self.visible or self.max_scroll <= 0) return false;
        const area = f.bounds(self.id + 6) orelse return false;
        const n = f.tree.node_index.get(focus orelse return false) orelse return false;
        const r = n.computed_layout orelse return false;
        const body = f.tree.node_index.get(self.id + 6) orelse return false;
        if (!@import("../viewer/interaction.zig").inScope(body, n.id)) return false;
        const old = self.offset;
        self.scroll(if (r.y < area.y + 4) r.y - area.y - 4 else @max(0, r.y + r.height + 4 - area.y - area.height));
        return old != self.offset;
    }
};
