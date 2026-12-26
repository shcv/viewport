//! An embedded viewer for hosts that own their wgpu device, event loop and
//! frame arena. No platform bindings, timers or transport are required.
//! Frame data borrows the current arena and the viewer's glyph atlas.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const tree_mod = @import("../core/tree.zig");
const layout = @import("layout.zig");
const Spot = @import("place.zig").Spot;
const controls = @import("../source/controls.zig");
const core_mod = @import("viewer_core.zig");
const interaction = @import("interaction.zig");
const semantics = @import("semantics.zig");
const field = @import("field.zig");
const TextStack = @import("text_stack.zig").TextStack;
const scene = @import("gpu/scene.zig");
const instances = @import("gpu/instances.zig");
const Atlas = @import("gpu/atlas.zig").Atlas;
const Animator = @import("gpu/animator.zig").Animator;
const pictures = @import("pictures.zig");
const effects = @import("effects.zig");
const Rect = types.ComputedLayout;

/// Counts in a pair of contiguous streams, one entry per paint layer.
pub const Layer = extern struct { rects: u32, glyphs: u32 };

pub const DrawList = extern struct {
    rects: [*]const instances.RectInstance,
    rect_count: usize,
    glyphs: [*]const instances.GlyphInstance,
    glyph_count: usize,
    layers: [*]const Layer,
    layer_count: usize,
    atlas: [*]const u8,
    atlas_width: u32,
    atlas_height: u32,
    /// Increases when new shapes are added. A host can skip the upload
    /// entirely when the revision is unchanged for this viewer.
    atlas_revision: u32,
    /// Every picture there is, also those that do not show now.
    pictures: [*]const pictures.Picture,
    picture_count: usize,
    /// Every effect there is.
    effects: [*]const effects.Source,
    effect_count: usize,
    /// Which rects and glyphs have one, for each kind in their order.
    paints: [*]const effects.Paint,
    paint_count: usize,
};

pub const Snapshot = struct {
    nodes: []const semantics.Item,
    focus: ?u32,
    hover: ?u32,
    pressed: ?u32,
    scope: ?u32,
    selection: ?@import("editor.zig").Selection = null,
    caret: ?Rect = null,
    composing: bool = false,
    arena: Allocator,
    /// `nodes` as JSON, if it is known already.
    encoded: ?[]const u8 = null,

    pub fn jsonStringify(self: Snapshot, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("nodes");
        try jw.beginWriteRaw();
        try jw.writer.writeAll(self.encoded orelse semantics.encode(self.arena, self.nodes) catch return error.WriteFailed);
        jw.endWriteRaw();
        inline for (.{ "focus", "hover", "pressed", "scope", "selection", "caret", "composing" }) |name| {
            try jw.objectField(name);
            try jw.write(@field(self, name));
        }
        try jw.endObject();
    }
};

fn ignore(_: ?*anyopaque, _: core_mod.OutMessage) void {}

pub const Viewer = struct {
    core: core_mod.ViewerCore,
    atlas: Atlas,
    /// Give it the time before each frame to animate. See `Animator`.
    animator: Animator,
    /// What the app supplied for elements to show.
    pictures: pictures.Pictures,
    effects: effects.Effects,
    colors: Colors = .{},

    /// An app's own colors, by day and by night. The others stay as they are,
    /// and those that the user has set always win. Colors of controls, and of
    /// text on the accent, follow from these.
    pub const Colors = struct {
        light: []const Color = &.{},
        dark: []const Color = &.{},

        pub const Color = struct { @import("../core/slots.zig").TokenSlot, []const u8 };
    };

    pub fn init(a: Allocator) !Viewer {
        var core = try core_mod.ViewerCore.init(a, ignore, null);
        errdefer core.deinit();
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const c = controls.Controls{ .arena = scratch.allocator() };
        for (try c.styles()) |d| if (!try core.handleDefine(d.slot, d.value)) return error.InvalidStyle;
        return .{ .core = core, .atlas = try Atlas.build(a, 1024), .animator = .{ .allocator = a }, .pictures = .{ .allocator = a }, .effects = .{ .allocator = a } };
    }

    pub fn setDark(self: *Viewer, dark: bool) !void {
        if (self.core.theme_is_dark == dark) return;
        try self.applyColors(dark);
    }

    /// The colors are borrowed for as long as they are in use.
    pub fn setColors(self: *Viewer, colors: Colors) !void {
        self.colors = colors;
        try self.applyColors(self.core.theme_is_dark);
    }

    fn applyColors(self: *Viewer, dark: bool) !void {
        var changed = try self.core.setTheme(dark);
        changed.deinit();
        for (if (dark) self.colors.dark else self.colors.light) |color| {
            var result = try self.core.slots.define(@intFromEnum(color[0]), .{ .cell = .{ .string = color[1] } }, .viewer);
            result.changed.deinit();
        }
    }

    pub fn deinit(self: *Viewer) void {
        self.effects.deinit();
        self.pictures.deinit();
        self.animator.deinit();
        self.atlas.deinit();
        self.core.deinit();
    }

    /// The caller owns and resets the arena after consuming the frame.
    /// Build a fresh frame from app data after an event changes that data.
    pub fn begin(self: *Viewer, arena: Allocator, stack: ?*const TextStack, width: f32, height: f32) Frame {
        return .{
            .viewer = self,
            .arena = arena,
            .size = .{ .width = width, .height = height },
            .tree = tree_mod.createRenderTree(arena),
            .stack = stack,
        };
    }
};

pub const Frame = struct {
    viewer: *Viewer,
    arena: Allocator,
    size: Rect,
    tree: types.RenderTree,
    stack: ?*const TextStack,
    /// From the lowest to the highest.
    layers: std.ArrayList(interaction.Layer) = .empty,
    /// False if it is known that no element has a layer or place.
    lifted: bool = true,
    /// The root of the modal layer that has all input.
    scope: ?u32 = null,
    issues: std.ArrayList(@import("constraints.zig").Issue) = .empty,

    pub fn layoutRoot(self: *Frame, root: types.VNode) !void {
        try tree_mod.setTreeRoot(&self.tree, root);
        try self.arrange(self.tree.root.?, self.size);
    }

    /// A layer shares ID space and styles with the original tree, but its
    /// layout and clips are independent. Modal layers receive all input.
    pub fn overlay(self: *Frame, root: types.VNode, rect: Rect, modal: bool) !void {
        const n = try tree_mod.vnodeToRenderNode(self.arena, root, &self.tree.node_index);
        try self.arrange(n, rect);
        if (modal) self.scope = root.id;
    }

    /// Lay out a finished tree whose elements are already in the index, with the
    /// elements in it that have a place or a layer of their own.
    pub fn arrange(self: *Frame, root: *types.RenderNode, rect: Rect) !void {
        const first = self.layers.items.len;
        try self.layers.append(self.arena, .{ .root = root });
        var engine = layout.LayoutEngine.init(self.arena);
        engine.setTextStack(self.stack);
        engine.pictures = &self.viewer.pictures;
        engine.others = &self.tree.node_index;
        var out: Taken = .{};
        if (self.lifted) try self.take(root, first, null, &out);
        _ = try engine.layoutAt(root, rect);
        try self.issues.appendSlice(self.arena, engine.issues.items);
        // Outer ones come first, so what they are in has its size by now.
        for (out.placed.items) |it| {
            const place = it.node.extra.place.?;
            const window = if (it.window) |w| w.computed_layout orelse Rect{} else self.size;
            const anchor = if (place.anchor == types.Place.WINDOW) null else (if (place.anchor) |id| self.tree.node_index.get(id) else null) orelse it.owner;
            const spot: Spot = .{
                .window = window,
                .anchor = if (anchor) |n| n.computed_layout orelse Rect{} else window,
                .place = place,
                .lifted = it.node.layer() != 0,
            };
            const most = spot.limit();
            _ = try engine.layoutAt(it.node, spot.rect(try engine.sizeOf(it.node, most[0], most[1])));
            try self.issues.appendSlice(self.arena, engine.issues.items);
        }
        if (out.owners.items.len == 0) return;
        // Those with a layer are roots now. The others go back where they were.
        for (out.owners.items) |it| {
            const children = &it.node.children;
            children.clearRetainingCapacity();
            for (it.children) |child| if (child.layer() == 0) children.appendAssumeCapacity(child);
        }
        const declared = try self.arena.dupe(interaction.Layer, self.layers.items[first..]);
        self.layers.shrinkRetainingCapacity(first);
        try self.stackUp(declared, first, 0, first);
        const reach = self.router(0);
        for (self.layers.items[first..], first..) |layer, i| if (layer.root.flags().modal and layer.owner != null) {
            const window = reach.windowOf(i) orelse {
                self.scope = layer.root.id;
                continue;
            };
            for (self.layers.items[window..i], window..) |*below, j| if (reach.within(j, window)) {
                below.blocked = true;
            };
        };
    }

    const Taken = struct {
        placed: std.ArrayList(struct { node: *types.RenderNode, owner: *types.RenderNode, window: ?*types.RenderNode }) = .empty,
        /// The elements that these were taken from, with all their children.
        owners: std.ArrayList(struct { node: *types.RenderNode, children: []const *types.RenderNode }) = .empty,
    };

    /// Take what has a place out of the tree, and find the layers.
    fn take(self: *Frame, node: *types.RenderNode, layer: usize, window: ?*types.RenderNode, out: *Taken) Allocator.Error!void {
        const all = node.children.items;
        var found = false;
        var flow: usize = 0;
        var before: usize = 0;
        for (0..all.len) |i| {
            const child = all[i];
            const placed = child.extra.place != null;
            const lifts = child.layer() != 0;
            var base = layer;
            if ((placed or lifts) and !found) {
                found = true;
                try out.owners.append(self.arena, .{ .node = node, .children = try self.arena.dupe(*types.RenderNode, all) });
            }
            if (placed) try out.placed.append(self.arena, .{ .node = child, .owner = node, .window = window }) else {
                all[flow] = child;
                flow += 1;
            }
            if (lifts) {
                base = self.layers.items.len;
                try self.layers.append(self.arena, .{ .root = child, .owner = node, .base = layer, .before = before, .at = i });
            } else before += 1;
            try self.take(child, base, if (lifts and child.flags().window) child else window, out);
        }
        node.children.shrinkRetainingCapacity(flow);
    }

    /// Add layer `i` of those declared, and then the ones inside it by their
    /// number. Equal ones keep their order.
    fn stackUp(self: *Frame, declared: []const interaction.Layer, first: usize, i: usize, base: usize) Allocator.Error!void {
        const at = self.layers.items.len;
        var layer = declared[i];
        layer.base = base;
        try self.layers.append(self.arena, layer);
        var last: u64 = 0;
        while (true) {
            var next: u64 = std.math.maxInt(u64);
            for (declared[i + 1 ..], i + 1..) |l, j| {
                const order = @as(u64, l.root.layer()) << 32 | j;
                if (l.base == first + i and order > last) next = @min(next, order);
            }
            if (next == std.math.maxInt(u64)) return;
            last = next;
            try self.stackUp(declared, first, @as(u32, @truncate(next)), at);
        }
    }

    pub fn bounds(self: *const Frame, id: u32) ?Rect {
        const node = self.tree.node_index.get(id) orelse return null;
        return node.computed_layout;
    }

    pub fn router(self: *const Frame, now_ms: i64) interaction.Router {
        return .{ .tree = &self.tree, .core = &self.viewer.core, .stack = self.stack, .now_ms = now_ms, .scope = self.scope, .layers = self.layers.items };
    }

    pub fn snapshot(self: *const Frame) !Snapshot {
        var items: std.ArrayList(semantics.Item) = .empty;
        const router_now = self.router(0);
        for (self.layers.items, 0..) |layer, i| try semantics.collect(self.arena, layer.root, !router_now.reachable(i), &items);
        return self.snapshotOf(items.items, null);
    }

    /// The same with elements that are known already.
    pub fn snapshotOf(self: *const Frame, nodes: []const semantics.Item, encoded: ?[]const u8) !Snapshot {
        const core = &self.viewer.core;
        var state: Snapshot = .{
            .nodes = nodes,
            .encoded = encoded,
            .focus = core.focus_node,
            .hover = core.hover_node,
            .pressed = core.pressed_node orelse core.keyboard_pressed,
            .scope = self.scope,
            .arena = self.arena,
        };
        if (core.editor) |*ed| {
            if (self.tree.node_index.get(ed.id)) |n| {
                state.selection = ed.current.selection;
                state.caret = (try field.View.build(self.arena, n, self.stack, ed)).caret;
                state.composing = ed.preedit != null;
            }
        }
        return state;
    }

    pub fn drawList(self: *const Frame, scale: f32) !DrawList {
        if (!std.math.isFinite(scale) or scale <= 0) return error.InvalidScale;
        const a = self.arena;
        const atlas = &self.viewer.atlas;
        self.viewer.effects.follows = false;
        const roots = try a.alloc(?*types.RenderNode, self.layers.items.len);
        const owners = try a.alloc(?*types.RenderNode, roots.len);
        const clips = try a.alloc(?Rect, roots.len);
        const reach = self.router(0);
        for (roots, owners, clips, self.layers.items, 0..) |*root, *owner, *clip, layer, i| {
            root.* = layer.root;
            owner.* = layer.owner;
            const window = if (layer.owner != null and layer.root.flags().window) i else reach.windowOf(i);
            clip.* = if (window) |w| self.layers.items[w].root.computed_layout else null;
        }
        const result = try scene.buildLayers(a, &self.viewer.core, roots, atlas, self.stack, scale, self.size, .{ .animator = &self.viewer.animator, .index = &self.tree.node_index, .owners = owners, .clips = clips, .pictures = &self.viewer.pictures, .effects = &self.viewer.effects });
        const counts = result.counts();
        const rects = try a.alloc(instances.RectInstance, counts.rects);
        const glyphs = try a.alloc(instances.GlyphInstance, counts.glyphs);
        const layers = try a.alloc(Layer, result.layers.items.len);
        var ri: usize = 0;
        var gi: usize = 0;
        var marks: std.ArrayList(effects.Paint) = .empty;
        for (result.layers.items, layers) |layer, *entry| {
            for (layer.rects.items) |r| {
                rects[ri] = instances.rectInstance(r, scale);
                if (r.paint != 0) try self.mark(&marks, &result, r, ri, scale);
                ri += 1;
            }
            for (layer.glyphs.items) |g| {
                glyphs[gi] = instances.glyphInstance(g, scale);
                if (g.paint != 0) try self.mark(&marks, &result, g, gi, scale);
                gi += 1;
            }
            entry.* = .{ .rects = @intCast(layer.rects.items.len), .glyphs = @intCast(layer.glyphs.items.len) };
        }
        return .{
            .rects = rects.ptr,
            .rect_count = rects.len,
            .glyphs = glyphs.ptr,
            .glyph_count = glyphs.len,
            .layers = layers.ptr,
            .layer_count = layers.len,
            .atlas = atlas.pixels.ptr,
            .atlas_width = atlas.width,
            .atlas_height = atlas.height,
            .atlas_revision = atlas.revision,
            .pictures = self.viewer.pictures.map.values().ptr,
            .picture_count = self.viewer.pictures.map.count(),
            .effects = self.viewer.effects.map.values().ptr,
            .effect_count = self.viewer.effects.map.count(),
            .paints = marks.items.ptr,
            .paint_count = marks.items.len,
        };
    }

    /// Note that instance number `at` has an effect, if it can be seen.
    fn mark(self: *const Frame, marks: *std.ArrayList(effects.Paint), all: *const scene.Scene, item: anytype, at: usize, scale: f32) !void {
        const w = self.size;
        const c = item.clip;
        if (@min(item.x + item.w, c.x1, w.x + w.width) <= @max(item.x, c.x0, w.x) or @min(item.y + item.h, c.y1, w.y + w.height) <= @max(item.y, c.y0, w.y)) return;
        const v = self.viewer;
        const p = all.paints.items[item.paint - 1];
        const animator = &v.animator;
        // Precise enough for an hour, then it starts again.
        const seconds: f32 = if (animator.still) 0 else @floatCast(@mod(animator.now orelse 0, 3600_000) / 1000);
        const needs = v.effects.uses(p.slot);
        if (!animator.still and animator.now != null and needs.time) animator.busy = true;
        if (needs.pointer) v.effects.follows = true;
        const pointer = effects.Effects.pointer(v.core.pointer);
        const next: effects.Paint = .{
            .box = instances.scaleBox(p.box.x, p.box.y, p.box.width, p.box.height, scale),
            .light = .{ pointer[0] * scale, pointer[1] * scale, scale * p.scale, seconds },
            .state = .{ p.hover, p.press, p.corner_radius * scale, @floatFromInt(p.corners) },
            .values = p.values,
            .opacity = .{ p.opacity, 0, 0, 0 },
            .effect = p.slot,
            .glyphs = @intFromBool(@TypeOf(item) == scene.GlyphPrimitive),
            .first = @intCast(at),
            .count = 1,
        };
        // Letters of one text go together.
        if (marks.items.len > 0) {
            const last = &marks.items[marks.items.len - 1];
            var same = next;
            same.first = last.first;
            same.count = last.count;
            if (last.first + last.count == at and std.mem.eql(u8, std.mem.asBytes(last), std.mem.asBytes(&same))) {
                last.count += 1;
                return;
            }
        }
        try marks.append(self.arena, next);
    }
};

test "embedded controls share IDs, hit testing and semantics through modal overlays" {
    const t = std.testing;
    var v = try Viewer.init(t.allocator);
    defer v.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const c = controls.Controls{ .arena = arena.allocator() };
    var f = v.begin(c.arena, null, 360, 200);
    var kids = [_]types.VNode{
        c.field(10, .{ .name = "Wall height", .value = "97" }),
        try c.checkbox(20, .{ .label = "Include window", .checked = true }),
        try c.combo(30, .{ .name = "Finish", .value = "Wood", .expanded = true }),
    };
    try f.layoutRoot(.{ .id = 1, .node_type = .box, .props = .{}, .children = &kids });
    var options = [_]types.VNode{ try c.listItem(41, .{ .label = "Wood" }), try c.listItem(43, .{ .label = "Brick" }) };
    try f.overlay(.{ .id = 40, .node_type = .box, .props = .{ .role = .listbox, .name = "Finish" }, .children = &options }, .{ .x = 0, .y = 100, .width = 150, .height = 72 }, true);
    try f.router(0).tab(false);
    const state = try f.snapshot();
    try t.expectEqual(@as(?u32, 41), state.focus);
    try t.expectEqual(@as(usize, 6), state.nodes.len);
    try t.expect(semantics.find(state.nodes, .checkbox, "Include window").?.checked);
    try t.expectEqualStrings("97", semantics.find(state.nodes, .textbox, "Wall height").?.value.?);
    try t.expect(semantics.find(state.nodes, .combobox, "Finish").?.expanded);
    const out = try f.drawList(2);
    try t.expectEqual(@as(usize, 2), out.layer_count);
    try t.expect(out.layers[0].glyphs > 0 and out.layers[1].rects > 0);
    const again = try f.drawList(2);
    try t.expectEqual(out.atlas_revision, again.atlas_revision);
}

test "elements outside the window are skipped, and nothing visible is" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var v = try Viewer.init(arena.allocator());
    const c = controls.Controls{ .arena = arena.allocator() };
    const rows = try c.arena.alloc(types.VNode, 200);
    for (rows, 0..) |*row, i| row.* = c.field(@intCast(10 + i), .{ .name = "Height", .value = "96" });
    var f = v.begin(c.arena, null, 300, 200);
    try f.layoutRoot(.{ .id = 1, .node_type = .box, .props = .{}, .children = rows });
    // Turned lines and focus rings draw outside their own box.
    f.tree.root.?.children.items[150].stroke_axis = .{ 0, 1 };
    var random = std.Random.DefaultPrng.init(3);
    for (0..200) |_| {
        f.size.x = random.random().float(f32) * 400 - 200;
        f.size.y = random.random().float(f32) * 9000 - 500;
        try f.router(0).focus(10 + random.random().uintLessThan(u32, 200), true);
        const some = try f.drawList(1);
        const all = try scene.buildLayers(c.arena, &v.core, &.{f.tree.root}, &v.atlas, null, 1, .{ .x = -1e6, .y = -1e6, .width = 2e6, .height = 2e6 }, null);
        var kept: usize = 0;
        const list = some.rects[0..some.rect_count];
        for (all.layers.items[0].rects.items) |r| {
            const item = instances.rectInstance(r, 1);
            if (kept < list.len and std.meta.eql(item, list[kept])) {
                kept += 1;
                continue;
            }
            const reach: f32 = if (r.stroke_axis != null) @max(r.w, r.h) else 0;
            const apart = r.x - reach >= f.size.x + f.size.width or r.x + r.w + reach <= f.size.x or
                r.y - reach >= f.size.y + f.size.height or r.y + r.h + reach <= f.size.y;
            try t.expect(apart);
        }
        try t.expectEqual(list.len, kept);
        try t.expect(some.rect_count < 60);
    }
}

test "an inactive window keeps its place, and a field keeps its undo history" {
    const t = std.testing;
    var v = try Viewer.init(t.allocator);
    defer v.deinit();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const c = controls.Controls{ .arena = arena.allocator() };
    const Page = struct {
        fn show(viewer: *Viewer, ctl: controls.Controls, first: ?[]const u8) !Frame {
            var f = viewer.begin(ctl.arena, null, 300, 200);
            const kids = try ctl.arena.alloc(types.VNode, 2);
            kids[0] = ctl.field(10, .{ .value = first orelse "" });
            if (first == null) kids[0].id = 12;
            kids[1] = ctl.field(20, .{ .value = "x" });
            try f.layoutRoot(.{ .id = 1, .node_type = .box, .props = .{}, .children = kids });
            try f.router(0).reconcile();
            return f;
        }
        fn undo(f: Frame) !interaction.Result {
            return f.router(0).dispatch(.{ .input = .{ .kind = .key, .key_name = "z", .modifiers = types.Modifiers.control } });
        }
    };
    var f = try Page.show(&v, c, "96");
    try f.router(0).focus(10, false);
    _ = try f.router(0).dispatch(.{ .text = .{ .value = "5" } });
    v.core.editor.?.select(1, 3);
    _ = try f.router(0).dispatch(.{ .preedit = .{ .value = "に" } });
    _ = try f.router(0).dispatch(.deactivate);
    f = try Page.show(&v, c, "965");
    try t.expectEqual(@as(?u32, 10), v.core.focus_node);
    try t.expectEqualStrings("65", v.core.editor.?.selected());
    try t.expect(v.core.editor.?.preedit == null and !v.core.editor.?.caret_visible);

    // Leave for another field, then come back.
    try f.router(0).focus(20, false);
    f = try Page.show(&v, c, "965");
    try f.router(0).focus(10, false);
    try t.expectEqual(@as(?u32, 10), (try Page.undo(f)).edited);
    try t.expectEqualStrings("96", v.core.editor.?.current.text);
    try f.router(0).focus(20, false);
    f = try Page.show(&v, c, "96");
    try f.router(0).focus(10, false);
    try t.expect(try v.core.editor.?.restore(true));

    // A new value, a missing field and an explicit reset each drop it.
    for ([_]?[]const u8{ "97", null, "965" }) |other| {
        f = try Page.show(&v, c, "965");
        try f.router(0).focus(10, false);
        _ = try f.router(0).dispatch(.{ .text = .{ .value = "1", .source = .paste } });
        const now = try c.arena.dupe(u8, v.core.editor.?.current.text);
        try f.router(0).focus(20, false);
        try t.expectEqual(@as(usize, 1), v.core.parked.items.len);
        if (other != null and std.mem.eql(u8, other.?, "965")) v.core.forgetEdits() else _ = try Page.show(&v, c, other);
        try t.expectEqual(@as(usize, 0), v.core.parked.items.len);
        f = try Page.show(&v, c, now);
        try f.router(0).focus(10, false);
        try t.expectEqual(@as(?u32, null), (try Page.undo(f)).edited);
        try f.router(0).focus(null, false);
    }
}

test "nonmodal layers participate in tab order, hit testing and slider capture" {
    const t = std.testing;
    const a = t.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var viewer = try Viewer.init(a);
    defer viewer.deinit();
    const c = controls.Controls{ .arena = arena.allocator() };
    var f = viewer.begin(c.arena, null, 256, 200);
    try f.layoutRoot(try c.button(10, .{ .label = "base" }));
    try f.overlay(try c.slider(20, .{ .name = "Text size", .range = .{ .min = 80, .max = 150, .step = 5, .value = 100 } }), .{ .x = 30, .y = 20, .width = 150, .height = 32 }, false);
    const router = f.router(0);
    try t.expectEqual(@as(u32, 20), router.hit(45, 35).?.id);
    try t.expectEqual(@as(u32, 10), router.hit(45, 100).?.id);
    try router.tab(false);
    try router.tab(false);
    try t.expectEqual(@as(?u32, 20), viewer.core.focus_node);
    const k = try router.dispatch(.{ .input = .{ .kind = .key, .key_name = "ArrowLeft" } });
    try t.expectEqual(@as(f32, 95), k.adjusted.?.value);
    _ = try router.dispatch(.{ .input = .{ .kind = .pointer_down, .x = 40, .y = 35, .buttons = 1 } });
    const drag = try router.dispatch(.{ .input = .{ .kind = .pointer_move, .x = 245, .y = 100, .buttons = 1 } });
    try t.expectEqual(@as(f32, 150), drag.adjusted.?.value);
    const state = try f.snapshot();
    try t.expectEqual(@as(f32, 5), semantics.find(state.nodes, .slider, "Text size").?.range.?.step);
}
