//! Embedded drawing convenience for hosts that want the viewer's text,
//! theme colors and atlas inside an app-drawn area. Coordinates are local
//! to the surface. Anonymous drawing primitives are distinct from named
//! objects that participate in accessibility, focus and activation.
const std = @import("std");
const types = @import("../core/types.zig");
const Rect = types.ComputedLayout;

pub const Surface = struct {
    tree: *types.RenderTree,
    node: *types.RenderNode,
    bounds: Rect,

    pub fn get(tree: *types.RenderTree, id: u32) ?Surface {
        const node = tree.node_index.get(id) orelse return null;
        if (node.node_type != .canvas or !(node.props.surface orelse false)) return null;
        return .{ .tree = tree, .node = node, .bounds = node.computed_layout orelse return null };
    }

    /// The surface owns the lifetime of all primitives via its frame arena.
    /// Use the semantic description on the surface for accessible content.
    pub fn draw(self: Surface, kind: enum { box, text, image }, rect: Rect, props: types.NodeProps) !void {
        const a = self.node.allocator;
        const child = try a.create(types.RenderNode);
        child.* = try .init(a, 0, switch (kind) {
            .box => .box,
            .text => .text,
            .image => .image,
        }, props);
        child.computed_layout = .{ .x = self.bounds.x + rect.x, .y = self.bounds.y + rect.y, .width = rect.width, .height = rect.height };
        try self.node.addChild(child);
    }

    pub const Object = struct {
        name: []const u8,
        role: enum { img, button, checkbox, radio, option, heading } = .img,
        description: ?[]const u8 = null,
        action: ?[]const u8 = null,
        states: []const []const u8 = &.{},
        toggle: bool = false,
        tab_index: ?i32 = null,
        /// Disable rectangular hit testing for paths that need precise
        /// app hit tests. Direct activation by ID still works.
        hit_test: bool = true,
    };

    /// Add one description per meaningful object, independent of the
    /// number of draw calls. Call after drawing so focus rings are on top.
    /// Completely clipped objects are excluded. Names borrow frame storage.
    pub fn object(self: Surface, id: u32, rect: Rect, o: Object) !void {
        if (id == 0 or self.tree.node_index.contains(id)) return error.DuplicateNodeId;
        if (o.name.len == 0) return error.MissingName;
        for ([_]f32{ rect.x, rect.y, rect.width, rect.height }) |v| if (!std.math.isFinite(v)) return error.InvalidBounds;
        if (rect.width < 0 or rect.height < 0) return error.InvalidBounds;
        const x0 = @max(0, rect.x);
        const y0 = @max(0, rect.y);
        const x1 = @min(self.bounds.width, rect.x + rect.width);
        const y1 = @min(self.bounds.height, rect.y + rect.height);
        if (x1 <= x0 or y1 <= y0) return;
        const a = self.node.allocator;
        const child = try a.create(types.RenderNode);
        errdefer a.destroy(child);
        const interactive = o.role != .img and o.role != .heading;
        child.* = try .init(a, id, .box, .{
            .name = o.name,
            .description = o.description,
            .role = switch (o.role) {
                inline else => |role| @field(types.Role, @tagName(role)),
            },
            .action = o.action,
            .interactive = if (interactive) .clickable else null,
            .toggle = o.toggle,
            .states = o.states,
            .tab_index = o.tab_index,
        });
        child.pointer_passthrough = !o.hit_test;
        child.computed_layout = .{ .x = self.bounds.x + x0, .y = self.bounds.y + y0, .width = x1 - x0, .height = y1 - y0 };
        try self.tree.node_index.putNoClobber(id, child);
        errdefer _ = self.tree.node_index.remove(id);
        try self.node.addChild(child);
        // An image is atomic to accessibility APIs. A named drawing with
        // children needs a group for assistive tools to reach each object.
        if (self.node.props.role == null or self.node.props.role == .img) self.node.props.role = .group;
    }

    /// A round-ended segment, batched with rectangles. Length and
    /// orientation live on this frame's anonymous primitive only.
    pub fn line(self: Surface, from: [2]f32, to: [2]f32, width: f32, color: types.ColorRef) !void {
        for ([_]f32{ from[0], from[1], to[0], to[1], width }) |value| {
            if (!std.math.isFinite(value) or @abs(value) > 1e7) return error.InvalidStroke;
        }
        if (width <= 0) return error.InvalidStroke;
        const dx = to[0] - from[0];
        const dy = to[1] - from[1];
        const len = @sqrt(dx * dx + dy * dy);
        try self.draw(.box, .{
            .x = (from[0] + to[0] - len - width) / 2,
            .y = (from[1] + to[1] - width) / 2,
            .width = len + width,
            .height = width,
        }, .{ .background = color, .border_radius = width / 2 });
        self.node.children.items[self.node.children.items.len - 1].stroke_axis =
            if (len > 0) .{ dx / len, dy / len } else .{ 1, 0 };
    }

    pub fn contains(self: Surface, x: f32, y: f32) bool {
        const r = self.bounds;
        return x >= r.x and x < r.x + r.width and y >= r.y and y < r.y + r.height;
    }
};
