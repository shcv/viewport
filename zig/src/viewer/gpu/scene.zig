// scene.zig — typed primitive scene, GPU analogue of ../paint.zig's
// framebuffer paint pass (see specs/research/text-rendering-zed.org for the
// GPUI precedent this borrows from).
//
// `buildScene` walks an already-laid-out tree (same `computed_layout` a
// `LayoutEngine.layout()` call fills in — the exact input `paint()` takes)
// and, instead of blitting pixels into a `Framebuffer`, emits typed
// primitives: `RectPrimitive` for backgrounds/borders/separators/underlines
// /strikethroughs, `GlyphPrimitive` for text (one quad per *glyph*, not per
// ink pixel — the atlas + nearest-neighbor sampling reproduces the bitmap
// font's blocky look from a single textured quad per character; see
// `gpu/atlas.zig`). It reuses `paint.Ctx` for state/token/color-ref
// resolution and `paint.runPaint` for per-run styling, so the two backends
// cannot disagree on *how* something resolves — only on where the result
// goes.
//
// Painter's-algorithm layering: a tree lands in one `Layer`,
// drawn rects-then-glyphs (GPUI's shadows→rects→glyphs→icons→images type
// order, minus the primitive kinds Viewport doesn't have yet). That's only
// safe because Viewport's layout is flex-only — siblings never overlap —
// so "all rects, then all glyphs, in tree order" paints identically to
// interleaving them per node the way `paintNode` does. Layers can overlap
// the rest, so each has a `Layer`, as has each element that is leaving.
//
// Clipping matches `Framebuffer`'s clip-rect stack (`raster.zig`) exactly:
// scroll regions and wrapped text push an intersected clip rect; each
// primitive carries the clip rect active when it was emitted, so the GPU
// fragment shader can discard outside it (see rect.wgsl) the same
// way `Framebuffer.blend` silently no-ops outside its clip.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../../core/types.zig");
const layout_mod = @import("../layout.zig");
const raster = @import("../raster.zig");
const font = @import("../font.zig");
const icons = @import("../icons.zig");
const paint = @import("../paint.zig");
const viewer_core_mod = @import("../viewer_core.zig");
const shape_mod = @import("../shape.zig");
const atlas_mod = @import("atlas.zig");
const pictures_mod = @import("../pictures.zig");
const effects_mod = @import("../effects.zig");
const text_stack_mod = @import("../text_stack.zig");
const TextStack = text_stack_mod.TextStack;

const RenderNode = types.RenderNode;
const ComputedLayout = types.ComputedLayout;
const TextRun = types.TextRun;
const RGBA = raster.RGBA;
const ViewerCore = viewer_core_mod.ViewerCore;
const Ctx = paint.Ctx;
const Atlas = atlas_mod.Atlas;
const animator_mod = @import("animator.zig");
const Animator = animator_mod.Animator;
const Picture = animator_mod.Picture;

pub const Color = struct {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    a: f32 = 1,

    fn from(c: RGBA) Color {
        return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
    }
};

/// Pixel-space clip rect. `FULL` is "no clipping" (a viewport-sized scene
/// will always be inside it).
pub const ClipRect = struct {
    x0: f32 = -1e30,
    y0: f32 = -1e30,
    x1: f32 = 1e30,
    y1: f32 = 1e30,

    pub const FULL: ClipRect = .{};

    fn both(self: ClipRect, other: ClipRect) ClipRect {
        return .{ .x0 = @max(self.x0, other.x0), .y0 = @max(self.y0, other.y0), .x1 = @min(self.x1, other.x1), .y1 = @min(self.y1, other.y1) };
    }

    fn intersect(self: ClipRect, x: f32, y: f32, w: f32, h: f32) ClipRect {
        return .{
            .x0 = @max(self.x0, x),
            .y0 = @max(self.y0, y),
            .x1 = @min(self.x1, x + w),
            .y1 = @min(self.y1, y + h),
        };
    }

    fn empty(self: ClipRect) bool {
        return self.x1 <= self.x0 or self.y1 <= self.y0;
    }
};

pub const RectPrimitive = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    color: Color,
    /// Outer corner radius for the rounded-rect SDF (see
    /// rect.wgsl). `0` = plain rectangle, rendered identically to before
    /// this field existed (the shader's SDF degenerates to a plain box test
    /// at `corner_radius = 0`, but see the CPU-parity note below).
    corner_radius: f32 = 0,
    /// The kinds of the corners, as `types.Corners.bits`.
    corners: u8 = 0,
    /// `0` = filled rect. `> 0` = a border *ring* of this stroke width,
    /// evaluated as outer-SDF-minus-inner-SDF in the fragment shader (the
    /// GPU equivalent of `raster.zig`'s `strokeRoundedRect`/`strokeRect`,
    /// which paint.zig/scene.zig used to emit as four separate filled
    /// rects). Ring mode works for `corner_radius = 0` too (a square ring),
    /// so non-rounded borders route through the same field.
    border_width: f32 = 0,
    /// Filled up to the inner edge of a solid border this wide. The border
    /// smooths that edge, and its own outer one: were the filling smoothed as
    /// well, pixels on the corner would be covered twice.
    under: f32 = 0,
    stroke_axis: ?[2]f32 = null,
    /// A shadow: full inside, gone this far outside.
    blur: f32 = 0,
    /// Part of a shape.
    mask: ?Mask = null,
    picture: ?struct { id: u32, uv: atlas_mod.UvRect, scaled: bool = false } = null,
    /// Which of the scene's paints colors it, counted from one.
    paint: u32 = 0,
    clip: ClipRect,

    /// The coverage in the atlas, or null where all of it is covered. `uv` is
    /// filled in at the end.
    pub const Mask = struct { key: ?atlas_mod.Key, uv: ?atlas_mod.UvRect = null };
};

pub const GlyphPrimitive = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    uv: atlas_mod.UvRect,
    /// Set for glyphs added to the atlas while the scene is built. The atlas
    /// may still grow, so `uv` is filled in at the end.
    atlas_key: ?atlas_mod.Key = null,
    /// Where that is, if it is known already.
    region: ?atlas_mod.PixelRect = null,
    color: Color,
    clip: ClipRect,
    /// It is being scaled, so it need not lie on whole pixels.
    scaled: bool = false,
    paint: u32 = 0,
};

/// What the effect of one element gets, besides what is the same for all.
pub const Paint = struct {
    slot: u32,
    box: ComputedLayout,
    corner_radius: f32,
    corners: u8,
    values: [8]f32,
    hover: f32,
    press: f32,
    opacity: f32 = 1,
    /// It is drawn this much larger.
    scale: f32 = 1,
};

pub const Layer = struct {
    rects: std.ArrayList(RectPrimitive) = .empty,
    glyphs: std.ArrayList(GlyphPrimitive) = .empty,

    fn deinit(self: *Layer, allocator: Allocator) void {
        self.rects.deinit(allocator);
        self.glyphs.deinit(allocator);
    }
};

pub const Scene = struct {
    allocator: Allocator,
    /// Resolved SURFACE (or fallback) — the color the render target should
    /// be cleared to before drawing any layer, matching `paint()`'s
    /// `fb.clear(surface)`.
    clear_color: Color,
    layers: std.ArrayList(Layer) = .empty,
    paints: std.ArrayList(Paint) = .empty,
    /// What is added next has this one.
    paint: u32 = 0,

    pub fn deinit(self: *Scene) void {
        self.paints.deinit(self.allocator);
        for (self.layers.items) |*layer| layer.deinit(self.allocator);
        self.layers.deinit(self.allocator);
    }

    fn lastLayer(self: *Scene) !*Layer {
        if (self.layers.items.len == 0) try self.layers.append(self.allocator, .{});
        return &self.layers.items[self.layers.items.len - 1];
    }

    fn pushRect(self: *Scene, r: RectPrimitive) !void {
        const layer = try self.lastLayer();
        try layer.rects.append(self.allocator, r);
        layer.rects.items[layer.rects.items.len - 1].paint = self.paint;
    }

    fn pushGlyph(self: *Scene, g: GlyphPrimitive) !void {
        const layer = try self.lastLayer();
        try layer.glyphs.append(self.allocator, g);
        layer.glyphs.items[layer.glyphs.items.len - 1].paint = self.paint;
    }

    /// Total rect/glyph counts across all layers — handy for tests/logging.
    pub fn counts(self: *const Scene) struct { rects: usize, glyphs: usize } {
        var r: usize = 0;
        var g: usize = 0;
        for (self.layers.items) |layer| {
            r += layer.rects.items.len;
            g += layer.glyphs.items.len;
        }
        return .{ .rects = r, .glyphs = g };
    }
};

/// Moves, resizes and fades what an element and everything in it drew.
const Mover = struct {
    opacity: f32,
    scale: f32,
    x: f32,
    y: f32,
    clip: ClipRect,

    /// Scales around `origin`.
    fn init(pose: types.Pose, origin: [2]f32, clip: ClipRect) Mover {
        // On whole pixels, or text would blur and lines flicker.
        const dx = @round(pose.x);
        const dy = @round(pose.y);
        return .{ .opacity = pose.opacity, .scale = pose.scale, .x = dx + origin[0] * (1 - pose.scale), .y = dy + origin[1] * (1 - pose.scale), .clip = clip };
    }

    fn applyTo(m: Mover, p: *Paint) void {
        const b = p.box;
        p.box = .{ .x = b.x * m.scale + m.x, .y = b.y * m.scale + m.y, .width = b.width * m.scale, .height = b.height * m.scale };
        p.corner_radius *= m.scale;
        p.scale *= m.scale;
        p.opacity *= m.opacity;
    }

    fn apply(m: Mover, item: anytype) void {
        item.color.a *= m.opacity;
        item.x = item.x * m.scale + m.x;
        item.y = item.y * m.scale + m.y;
        item.w *= m.scale;
        item.h *= m.scale;
        const c = item.clip;
        item.clip = m.clip.both(.{ .x0 = c.x0 * m.scale + m.x, .y0 = c.y0 * m.scale + m.y, .x1 = c.x1 * m.scale + m.x, .y1 = c.y1 * m.scale + m.y });
        if (@TypeOf(item) == *RectPrimitive) {
            item.corner_radius *= m.scale;
            item.border_width *= m.scale;
            item.under *= m.scale;
            item.blur *= m.scale;
            if (m.scale != 1) if (item.picture) |*p| {
                p.scaled = true;
            };
        } else if (m.scale != 1) item.scaled = true;
    }
};

fn moved(rect: ComputedLayout, x: f32, y: f32) ComputedLayout {
    return .{ .x = rect.x + x, .y = rect.y + y, .width = rect.width, .height = rect.height };
}

/// For stacks when the node gives no size. The text engine uses the same.
const DEFAULT_SIZE: f32 = 14;

const Builder = struct {
    ctx: Ctx,
    /// Mutable so the platform-shaping path (`text_stack != null`) can grow
    /// it via `Atlas.insertGlyph` as new platform glyphs are encountered —
    /// canonical-only scenes never call any mutating method, so this is
    /// still safe for callers that only ever build canonical scenes (they
    /// just pass `&some_atlas` instead of `&some_const_atlas`).
    atlas: *Atlas,
    scene: *Scene,
    /// `null` (default): every glyph quad below comes from `atlas.lookupUv`
    /// against the codepoint — the pre-existing canonical path, unchanged.
    /// Set (see `buildScene`'s parameter) to shape+rasterize through a
    /// `PlatformStack` instead, inserting each newly-seen (glyph_id,
    /// variant) pair into `atlas` on demand via `Atlas.insertGlyph`.
    text_stack: ?*const TextStack = null,
    /// Target pixels per layout unit. Glyphs are drawn at this resolution.
    scale: f32 = 1,
    embedded: bool = false,
    /// The atlas was full already. Leave out shapes that do not fit in it.
    crowded: bool = false,
    /// The window. Elements entirely outside it are not drawn.
    window: ClipRect = .FULL,
    /// The same, also while something moves and `window` is not used.
    page: ClipRect = .FULL,
    animator: ?*Animator = null,
    motion: ?Motion = null,
    /// What the place of the elements being drawn counts from.
    home: ?animator_mod.Home = null,
    /// The same for the layers, once their owners are drawn.
    homes: []?animator_mod.Home = &.{},
    /// The nearest open element that is drawn again after it is gone.
    inside: ?u32 = null,

    /// Whether any of a node's own drawing can show. Children may still show,
    /// because only scroll areas and surfaces clip them.
    fn visible(self: *const Builder, node: *const RenderNode, rect: ComputedLayout, clip: ClipRect) bool {
        // A focus ring reaches past the box, and a slanted line may be turned any way inside it.
        const extra = paint.FOCUS_GAP + paint.FOCUS_WIDTH + if (node.stroke_axis != null) @max(rect.width, rect.height) else if (node.look.shadow) |s| @max(@abs(s.x), @abs(s.y)) + s.blur else 0;
        const shown = clip.intersect(self.window.x0, self.window.y0, self.window.x1 - self.window.x0, self.window.y1 - self.window.y0);
        return !shown.intersect(rect.x - extra, rect.y - extra, rect.width + 2 * extra, rect.height + 2 * extra).empty();
    }

    const Error = Failure(buildText) || Failure(buildInput) || Failure(icons.draw);

    fn Failure(comptime function: anytype) type {
        return @typeInfo(@typeInfo(@TypeOf(function)).@"fn".return_type.?).error_union.error_set;
    }

    fn colorOf(self: *Builder, ref: ?types.ColorRef, states: []const []const u8) ?Color {
        return .from(self.ctx.resolveColorRef(ref orelse return null, states) orelse return null);
    }

    /// What is drawn next has the element's effect, if that is for this part.
    /// Returns whether it is.
    fn paintWith(self: *Builder, node: *const RenderNode, part: @FieldType(types.Effect, "on"), states: []const []const u8) !bool {
        const effect = node.look.effect orelse return false;
        const m = self.motion orelse return false;
        const all = m.effects orelse return false;
        if (!all.allowed or effect.on != part or !all.map.contains(effect.slot)) return false;
        var values: [8]f32 = @splat(0);
        for (values[0..@min(8, effect.values.len)], effect.values[0..@min(8, effect.values.len)]) |*to, v| to.* = if (std.math.isFinite(v)) v else 0;
        var hover = false;
        var press = false;
        for (states) |name| {
            hover = hover or std.mem.eql(u8, name, "hover");
            press = press or std.mem.eql(u8, name, "pressed");
        }
        const now = if (node.id == 0 or node.id >= animator_mod.UNSTABLE) null else m.animator.now;
        const h, const p, const changes = try all.progress(node.id, hover, press, now, node.look.transition);
        if (changes) m.animator.busy = true;
        try self.scene.paints.append(self.scene.allocator, .{
            .slot = effect.slot,
            .box = node.computed_layout.?,
            .corner_radius = node.look.border_radius orelse 0,
            .corners = types.Corners.bits(node.look.corners),
            .values = values,
            .hover = h,
            .press = p,
        });
        self.scene.paint = @intCast(self.scene.paints.items.len);
        return true;
    }

    fn build(self: *Builder, node: *RenderNode, clip: ClipRect) Error!void {
        const look = node.look;
        if (look.pose == null and look.transition == null and look.enter == null and look.exit == null) return self.draw(node, clip, null);
        const states = self.ctx.statesFor(node);
        const target: animator_mod.Shown = .{
            .pose = look.pose orelse .{},
            .background = self.colorOf(look.background, states),
            .border = if (look.border) |b| self.colorOf(b.color, states) orelse Color.from(paint.FALLBACK_BORDER) else null,
        };
        const rect = node.computed_layout orelse return;
        const shown = if (self.animator) |a| try a.show(node.id, look, target, rect, self.home, self.inside) else target;
        const kept = if (self.animator) |a| a.keep(node.id) else null;
        const pose = animator_mod.finite(shown.pose);
        if (kept == null and std.meta.eql(pose, types.Pose{})) return self.draw(node, clip, &shown);

        const box = source: {
            const m = self.motion orelse break :source rect;
            const from = m.index.get(node.extra.source orelse break :source rect) orelse break :source rect;
            break :source from.computed_layout orelse rect;
        };
        const origin = .{ box.x + box.width / 2, box.y + box.height / 2 };
        const layer = try self.scene.lastLayer();
        const r = layer.rects.items.len;
        const g = layer.glyphs.items.len;
        const paints = self.scene.paints.items.len;
        const outer = .{ self.window, self.inside };
        // It may come into view, or out of it, when it moves.
        self.window = .FULL;
        if (kept != null) self.inside = node.id;
        try self.draw(node, .FULL, &shown);
        self.window, self.inside = outer;
        // Drawing may have moved the table of tracks, but not this picture.
        if (kept != null) if (self.animator.?.keep(node.id)) |picture| {
            const a = self.animator.?.allocator;
            picture.rects.clearRetainingCapacity();
            picture.glyphs.clearRetainingCapacity();
            try picture.rects.appendSlice(a, layer.rects.items[r..]);
            try picture.glyphs.appendSlice(a, layer.glyphs.items[g..]);
            picture.paints.clearRetainingCapacity();
            try picture.paints.appendSlice(a, self.scene.paints.items[paints..]);
            for (picture.rects.items) |*item| item.paint -|= @intCast(paints);
            for (picture.glyphs.items) |*item| item.paint -|= @intCast(paints);
            picture.clip = clip;
            picture.origin = origin;
        };
        self.move(layer, r, g, paints, .init(pose, origin, clip));
    }

    fn move(self: *Builder, layer: *Layer, r: usize, g: usize, paints: usize, m: Mover) void {
        if (m.opacity <= 0 or m.scale <= 0) {
            layer.rects.shrinkRetainingCapacity(r);
            layer.glyphs.shrinkRetainingCapacity(g);
            return;
        }
        for (self.scene.paints.items[paints..]) |*p| m.applyTo(p);
        for (layer.rects.items[r..]) |*item| m.apply(item);
        for (layer.glyphs.items[g..]) |*item| m.apply(item);
    }

    /// Draw the elements that are gone but still leaving, over the others.
    fn leave(self: *Builder) !void {
        const a = self.animator orelse return;
        var last: u64 = 0;
        while (a.leaving(&last)) |it| {
            try self.scene.layers.append(self.scene.allocator, .{});
            const layer = try self.scene.lastLayer();
            const r = layer.rects.items.len;
            const paints = self.scene.paints.items.len;
            try self.scene.paints.appendSlice(self.scene.allocator, it.picture.paints.items);
            for (it.picture.rects.items) |item| {
                if (item.mask) |m| if (m.key) |key| {
                    if (self.atlas.lookupUvFor(key) == null) continue;
                    _ = self.atlas.shapePieces(key.style);
                };
                var own = item;
                if (own.paint != 0) own.paint += @intCast(paints);
                try layer.rects.append(self.scene.allocator, own);
            }
            for (it.picture.glyphs.items) |glyph| {
                // Text sizes may have changed since, and with them the atlas.
                const key = glyph.atlas_key orelse continue;
                if (self.atlas.lookupUvFor(key) == null) continue;
                var own = glyph;
                // It may be elsewhere by now.
                own.region = null;
                if (own.paint != 0) own.paint += @intCast(paints);
                try layer.glyphs.append(self.scene.allocator, own);
            }
            self.move(layer, r, 0, paints, .init(it.pose, it.picture.origin, it.picture.clip));
        }
    }

    /// `shown` has the colors to use while they change.
    fn draw(self: *Builder, node: *RenderNode, clip: ClipRect, shown: ?*const animator_mod.Shown) Error!void {
        const rect = node.computed_layout orelse return;
        if (rect.width <= 0 or rect.height <= 0) return;
        const shape = node.extra.shape;
        if (!self.visible(node, if (shape) |s| reach(s, rect) else rect, clip)) {
            if (node.node_type == .scroll or node.node_type == .canvas) return;
            for (node.children.items) |child| try self.build(child, clip);
            return;
        }

        const radius = node.look.border_radius orelse 0;
        const corners = types.Corners.bits(node.look.corners);
        const states = self.ctx.statesFor(node);
        if (shape) |s| {
            if (node.look.shadow) |shadow| if (self.ctx.resolveColorRef(shadow.color, states)) |c| {
                try self.buildShape(s, moved(rect, shadow.x, shadow.y), if (shadow.blur > 0) .{ .glow = shadow.blur } else .fill, Color.from(c), clip);
            };
            const painted = try self.paintWith(node, .background, states);
            defer self.scene.paint = 0;
            if (if (shown) |now| now.background else self.colorOf(node.look.background, states)) |c| try self.buildShape(s, rect, .fill, c, clip) else if (painted) try self.buildShape(s, rect, .fill, .{ .a = 0 }, clip);
            self.scene.paint = 0;
            if (node.look.border) |b| {
                const c = if (shown) |now| now.border orelse Color{ .a = 0 } else self.colorOf(b.color, states) orelse Color.from(paint.FALLBACK_BORDER);
                const width = b.along();
                _ = try self.paintWith(node, .border, states);
                if (width > 0) try self.buildShape(s, rect, .{ .stroke = width }, c, clip);
            }
        }
        if (shape == null) if (node.look.shadow) |shadow| if (self.ctx.resolveColorRef(shadow.color, states)) |c| {
            try self.scene.pushRect(.{
                .x = rect.x + shadow.x,
                .y = rect.y + shadow.y,
                .w = rect.width,
                .h = rect.height,
                .color = Color.from(c),
                .corner_radius = radius,
                .corners = corners,
                .blur = @max(0, shadow.blur),
                .clip = clip,
            });
        };
        const painted = shape == null and try self.paintWith(node, .background, states);
        if (shape != null) {} else if ((if (shown) |s| s.background else self.colorOf(node.look.background, states)) orelse if (painted) Color{ .a = 0 } else null) |bg| try self.scene.pushRect(.{
            .x = rect.x,
            .y = rect.y,
            .w = rect.width,
            .h = rect.height,
            .color = bg,
            .corner_radius = radius,
            .corners = corners,
            .under = under: {
                const b = node.look.border orelse break :under 0;
                const width = b.even() orelse break :under 0;
                const c = if (shown) |s| s.border orelse break :under 0 else self.colorOf(b.color, states) orelse Color.from(paint.FALLBACK_BORDER);
                break :under if (radius > 0 and width > 0 and c.a >= 1) @max(1, @round(width)) else 0;
            },
            .stroke_axis = node.stroke_axis,
            .clip = clip,
        });
        self.scene.paint = 0;
        if (shape == null) if (node.look.border) |b| {
            const bc = if (shown) |s| s.border orelse Color{ .a = 0 } else self.colorOf(b.color, states) orelse Color.from(paint.FALLBACK_BORDER);
            _ = try self.paintWith(node, .border, states);
            defer self.scene.paint = 0;
            if (b.even()) |width| {
                if (width > 0) try self.pushStrokeRect(rect, width, bc, clip, radius, corners);
            } else for (b.lines(rect.x, rect.y, rect.width, rect.height)) |l| {
                if (l[2] > 0 and l[3] > 0) try self.scene.pushRect(.{ .x = l[0], .y = l[1], .w = l[2], .h = l[3], .color = bc, .clip = clip });
            }
        };

        switch (node.node_type) {
            .text => {
                _ = try self.paintWith(node, .text, states);
                defer self.scene.paint = 0;
                try self.buildText(node, rect, clip);
            },
            .separator => {
                const c = self.ctx.resolveToken(.border, &.{}) orelse paint.FALLBACK_BORDER;
                try self.scene.pushRect(.{
                    .x = rect.x,
                    .y = rect.y + @floor(rect.height / 2),
                    .w = rect.width,
                    .h = 1,
                    .color = Color.from(c),
                    .clip = clip,
                });
            },
            .input => try self.buildInput(node, rect, clip),
            .image, .canvas => image: {
                if (types.Picture.builtin(node.props.picture)) |icon| {
                    const size = @min(rect.width, rect.height);
                    const side = icons.pixels(size * self.scale);
                    const key = atlas_mod.Key{ .len = 6, .style = side, .variant = @intFromEnum(icon) };
                    if (!self.atlas.regions.contains(key)) {
                        _ = try self.atlas.insertGlyph(key, side, side, try icons.draw(self.ctx.arena, icon, side));
                    }
                    const tint = if (node.look.color) |ref| self.ctx.resolveColorRef(ref, states) else null;
                    _ = try self.paintWith(node, .text, states);
                    defer self.scene.paint = 0;
                    try self.scene.pushGlyph(.{
                        // On whole pixels, or its lines blur.
                        .x = @round((rect.x + (rect.width - size) / 2) * self.scale) / self.scale,
                        .y = @round((rect.y + (rect.height - size) / 2) * self.scale) / self.scale,
                        .w = size,
                        .h = size,
                        .uv = .{ .u0 = 0, .v0 = 0, .u1 = 0, .v1 = 0 },
                        .atlas_key = key,
                        .color = Color.from(tint orelse paint.FALLBACK_TEXT),
                        .clip = clip,
                    });
                    break :image;
                }
                if (self.embedded and node.node_type == .canvas) break :image;
                if (if (self.motion) |m| m.pictures else null) |all| if (all.find(node.props.picture)) |picture| {
                    // Inside the border.
                    const line = if (node.look.border) |b| b.even() orelse 0 else 0;
                    const inner: ComputedLayout = .{ .x = rect.x + line, .y = rect.y + line, .width = @max(0, rect.width - 2 * line), .height = @max(0, rect.height - 2 * line) };
                    const at = pictures_mod.placed(picture, node.look.fit orelse .contain, inner);
                    try self.scene.pushRect(.{
                        .x = at.box.x,
                        .y = at.box.y,
                        .w = at.box.width,
                        .h = at.box.height,
                        .color = .{},
                        .corner_radius = @max(0, radius - line),
                        .corners = corners,
                        .picture = .{ .id = picture.id, .uv = at.uv },
                        .clip = clip,
                    });
                    break :image;
                };
                const alt = node.props.name orelse (if (node.node_type == .canvas) "[canvas]" else "[image]");
                try self.pushStrokeRect(rect, 1, Color.from(paint.FALLBACK_BORDER), clip, 0, 0);
                const inner_clip = clip.intersect(rect.x, rect.y, rect.width, rect.height);
                _ = try self.buildGlyphRun(alt, rect.x + 3, rect.y + 3, node.look.size, Color.from(paint.FALLBACK_MUTED), .{}, inner_clip);
            },
            .box, .scroll => {},
        }

        const outer_home = self.home;
        defer self.home = outer_home;
        if (self.motion) |m| {
            if (node.id != 0 and node.id < animator_mod.UNSTABLE) self.home = .{ .id = node.id, .x = rect.x, .y = rect.y };
            if (node.node_type == .scroll) if (self.home) |*h| {
                h.x -= node.props.scroll_left orelse 0;
                h.y -= node.props.scroll_top orelse 0;
            };
            for (m.owners, self.homes) |owner, *home| if (owner == node) {
                home.* = self.home;
            };
        }
        if (node.node_type == .scroll or node.node_type == .canvas) {
            const inner_clip = clip.intersect(rect.x, rect.y, rect.width, rect.height);
            for (node.children.items) |child| try self.build(child, inner_clip);
            for (layout_mod.scrollBars(node)) |bar| if (bar) |b| try self.scene.pushRect(.{
                .x = b.x,
                .y = b.y,
                .w = b.width,
                .h = b.height,
                .color = Color.from(self.ctx.scrollBarColor()),
                .corner_radius = layout_mod.SCROLL_BAR / 2,
                .clip = inner_clip,
            });
        } else {
            for (node.children.items) |child| try self.build(child, clip);
        }

        if (self.ctx.focusRing(node, states)) |c| {
            const d = paint.FOCUS_GAP + paint.FOCUS_WIDTH;
            const outer: ComputedLayout = .{ .x = rect.x - d, .y = rect.y - d, .width = rect.width + 2 * d, .height = rect.height + 2 * d };
            // An area that scrolls cuts off what is outside it, but not the ring
            // of something that is inside.
            const inside = rect.x >= clip.x0 and rect.y >= clip.y0 and rect.x + rect.width <= clip.x1 and rect.y + rect.height <= clip.y1;
            const around: ClipRect = if (inside) .{ .x0 = clip.x0 - d, .y0 = clip.y0 - d, .x1 = clip.x1 + d, .y1 = clip.y1 + d } else clip;
            if (shape) |s| try self.buildShape(s, rect, .{ .ring = .{ paint.FOCUS_GAP, d } }, Color.from(c), around) else try self.pushStrokeRect(outer, paint.FOCUS_WIDTH, Color.from(c), around, paint.outerRadius(node, d), corners);
        }
    }

    /// The box with everything that a shape in it draws.
    fn reach(shape: types.Shape, rect: ComputedLayout) ComputedLayout {
        const b = shape_mod.bounds(shape, .in(shape, rect.width, rect.height)) orelse return rect;
        const x = @min(0, b[0]);
        const y = @min(0, b[1]);
        return .{ .x = rect.x + x, .y = rect.y + y, .width = @max(rect.width, b[2]) - x, .height = @max(rect.height, b[3]) - y };
    }

    /// In tiles, so that a large shape needs coverage only along its edges.
    /// They are kept in the atlas until it is full.
    fn buildShape(self: *Builder, shape: types.Shape, rect: ComputedLayout, ink: shape_mod.Ink, plain: Color, clip: ClipRect) !void {
        // An effect needs no color. The sign of the opacity marks a shape.
        const color: Color = if (plain.a <= 0 and self.scene.paint != 0) .{ .a = 1e-4 } else plain;
        if (color.a <= 0) return;
        const s = self.scale;
        const fit = shape_mod.Fit.in(shape, rect.width, rect.height).scaled(s);
        const line = ink.scaled(s);
        var area = shape_mod.bounds(shape, fit) orelse return;
        const more = 1 + line.reach();
        const x = @round(rect.x * s);
        const y = @round(rect.y * s);
        for (&area, 0..) |*v, i| v.* = if (i < 2) @floor(v.* - more) else @ceil(v.* + more);
        const page = self.page;
        for (0..2) |i| if (area[i + 2] - area[i] > 1024) {
            // Only what can be seen, in large steps to keep it while scrolling.
            const at = if (i == 0) x else y;
            const from = (if (i == 0) page.x0 else page.y0) * s - at;
            const to = (if (i == 0) page.x1 else page.y1) * s - at;
            area[i] = @max(area[i], @floor(from / 256) * 256);
            area[i + 2] = @min(area[i + 2], @ceil(to / 256) * 256, area[i] + 8192);
            if (area[i + 2] <= area[i]) return;
        };
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.sliceAsBytes(shape.points));
        h.update(std.mem.sliceAsBytes(shape.steps));
        h.update(std.mem.asBytes(&[_]f32{ fit.k, fit.at[0], fit.at[1] } ++ line.numbers() ++ area));
        const hash = h.final();
        const pieces = self.atlas.shapePieces(hash) orelse made: {
            const cut_up = self.cut(shape, fit, line, area, hash) catch |err| return if (err == error.AtlasFull and self.crowded) {} else err;
            try self.atlas.insertShape(hash, cut_up);
            break :made cut_up;
        };
        for (pieces) |p| try self.scene.pushRect(.{
            .x = (x + p.x) / s,
            .y = (y + p.y) / s,
            .w = p.w / s,
            .h = p.h / s,
            .color = color,
            .mask = .{ .key = p.key },
            .clip = clip,
        });
    }

    fn cut(self: *Builder, shape: types.Shape, fit: shape_mod.Fit, line: shape_mod.Ink, area: [4]f32, hash: u64) ![]const atlas_mod.Piece {
        const TILE = atlas_mod.Atlas.tile_size - 2;
        const a = self.atlas.allocator;
        var scratch: std.heap.ArenaAllocator = .init(a);
        defer scratch.deinit();
        const width: usize = @intFromFloat(area[2] - area[0]);
        const height: usize = @intFromFloat(area[3] - area[1]);
        // One more pixel around it, for smooth scaling.
        const stride = width + 2;
        const pixels = try shape_mod.cover(scratch.allocator(), shape, fit, line, .{ area[0] - 1, area[1] - 1 }, stride, height + 2);
        var out: std.ArrayList(atlas_mod.Piece) = .empty;
        errdefer out.deinit(a);
        var number: u32 = 0;
        var top: usize = 0;
        while (top < height) : (top += TILE) {
            const tall: usize = @min(TILE, height - top);
            var left: usize = 0;
            var solid = false;
            while (left < width) : (left += TILE) {
                const wide: usize = @min(TILE, width - left);
                var tile: [(TILE + 2) * (TILE + 2)]u8 = undefined;
                var low: u8 = 255;
                var high: u8 = 0;
                for (0..tall + 2) |row| {
                    const from = pixels[(top + row) * stride + left ..][0 .. wide + 2];
                    @memcpy(tile[row * (wide + 2) ..][0 .. wide + 2], from);
                    if (row > 0 and row <= tall) for (from[1 .. wide + 1]) |v| {
                        low = @min(low, v);
                        high = @max(high, v);
                    };
                }
                const last_solid = solid;
                solid = low == 255;
                if (high == 0) continue;
                if (solid and last_solid) {
                    out.items[out.items.len - 1].w += @floatFromInt(wide);
                    continue;
                }
                var key: ?atlas_mod.Key = null;
                if (!solid) {
                    key = .{ .len = 7, .style = hash };
                    std.mem.writeInt(u32, &key.?.bytes, number, .little);
                    number += 1;
                    try self.atlas.insertTile(key.?, @intCast(wide + 2), @intCast(tall + 2), tile[0 .. (wide + 2) * (tall + 2)]);
                }
                try out.append(a, .{ .x = area[0] + @as(f32, @floatFromInt(left)), .y = area[1] + @as(f32, @floatFromInt(top)), .w = @floatFromInt(wide), .h = @floatFromInt(tall), .key = key });
            }
        }
        return out.toOwnedSlice(a);
    }

    /// `radius = 0`: four filled edge-rects (unchanged from before rounded
    /// corners existed — matches `raster.zig`'s `strokeRect` exactly).
    /// `radius > 0`: a single ring `RectPrimitive` (`border_width > 0`) that
    /// the rect shader evaluates as outer-SDF-minus-inner-SDF — the GPU
    /// equivalent of `raster.zig`'s `strokeRoundedRect`.
    fn pushStrokeRect(self: *Builder, rect: ComputedLayout, width: f32, color: Color, clip: ClipRect, radius: f32, corners: u8) !void {
        const bw = @max(1.0, @round(width));
        const x = rect.x;
        const y = rect.y;
        const w = rect.width;
        const h = rect.height;
        if (radius > 0) {
            try self.scene.pushRect(.{
                .x = x,
                .y = y,
                .w = w,
                .h = h,
                .color = color,
                .corner_radius = radius,
                .corners = corners,
                .border_width = bw,
                .clip = clip,
            });
            return;
        }
        try self.scene.pushRect(.{ .x = x, .y = y, .w = w, .h = bw, .color = color, .clip = clip }); // top
        try self.scene.pushRect(.{ .x = x, .y = y + h - bw, .w = w, .h = bw, .color = color, .clip = clip }); // bottom
        try self.scene.pushRect(.{ .x = x, .y = y + bw, .w = bw, .h = h - 2 * bw, .color = color, .clip = clip }); // left
        try self.scene.pushRect(.{ .x = x + w - bw, .y = y + bw, .w = bw, .h = h - 2 * bw, .color = color, .clip = clip }); // right
    }

    fn buildText(self: *Builder, node: *RenderNode, rect: ComputedLayout, clip: ClipRect) !void {
        const text_clip = clip.intersect(rect.x, rect.y, rect.width, rect.height);
        if (text_clip.empty()) return;
        const block = try layout_mod.Paragraph.build(self.ctx.arena, self.text_stack, node, rect.width);
        var y = rect.y;
        for (block.lines) |line| {
            defer y += block.line_height;
            if (y >= text_clip.y1) break;
            if (y + block.line_height <= text_clip.y0) continue;
            var x = @round(rect.x + line.x);
            for (line.segments) |seg| {
                const style = paint.runPaint(&self.ctx, node, seg.run);
                const opts = @import("../paragraph.zig").withRun(block.options, seg.run);
                x += try self.buildGlyphRunDispatch(seg.text, x, y, opts, Color.from(style.color), .{
                    .bold = opts.weight.heavy(),
                    .underline = style.underline,
                    .strikethrough = style.strikethrough,
                }, text_clip);
            }
        }
    }

    /// Dispatches to the canonical (`buildGlyphRun`) or platform
    /// (`buildGlyphRunPlatform`) glyph-quad emitter depending on whether
    /// this `Builder` was constructed with a `text_stack` — kept as a thin
    /// wrapper so `buildText`/`buildInput` don't each need the branch.
    fn buildGlyphRunDispatch(self: *Builder, text: []const u8, x: f32, y: f32, base: text_stack_mod.ShapeOptions, color: Color, opts: RunOpts, clip: ClipRect) !f32 {
        if (self.text_stack) |stack| return self.buildGlyphRunPlatform(stack, text, x, y, base, color, opts, clip);
        return self.buildGlyphRun(text, x, y, base.size, color, opts, clip);
    }

    const RunOpts = struct { bold: bool = false, underline: bool = false, strikethrough: bool = false };

    /// One glyph quad per character (destination cell = GLYPH_W*scale x
    /// GLYPH_H*scale, atlas UV from `self.atlas`) — the GPU-side equivalent
    /// of `Framebuffer.drawText`'s per-ink-pixel blit, collapsed to a
    /// single instanced primitive per glyph because nearest-neighbor
    /// texture sampling of the same bitmap reproduces identical output.
    /// Returns the advance width, like `drawText` does.
    fn buildGlyphRun(self: *Builder, text: []const u8, x: f32, y: f32, size: ?f32, color: Color, opts: RunOpts, clip: ClipRect) !f32 {
        const s = font.scaleFor(size);
        const cx0: f32 = @round(x);
        var cx = cx0;
        const top: f32 = @round(y) + font.ASCENT_PAD * s;
        const cell_w = @as(f32, @floatFromInt(font.GLYPH_W)) * s;
        const cell_h = @as(f32, @floatFromInt(font.GLYPH_H)) * s;

        var it = (std.unicode.Utf8View.init(text) catch return 0).iterator();
        while (it.nextCodepointSlice()) |ch| {
            const drop: f32 = if (font.isDescender(ch)) 2 * s else 0;
            const uv = self.atlas.lookupUv(ch);
            const key = atlas_mod.Key.make(ch, 0);
            try self.scene.pushGlyph(.{ .x = cx, .y = top + drop, .w = cell_w, .h = cell_h, .uv = uv, .atlas_key = key, .color = color, .clip = clip });
            if (opts.bold) {
                try self.scene.pushGlyph(.{ .x = cx + 1, .y = top + drop, .w = cell_w, .h = cell_h, .uv = uv, .atlas_key = key, .color = color, .clip = clip });
            }
            cx += font.ADVANCE * s;
        }
        const advance = cx - cx0;
        if (opts.underline) {
            try self.scene.pushRect(.{
                .x = x,
                .y = y + (font.ASCENT_PAD + @as(f32, @floatFromInt(font.GLYPH_H))) * s + 1,
                .w = advance,
                .h = s,
                .color = color,
                .clip = clip,
            });
        }
        if (opts.strikethrough) {
            try self.scene.pushRect(.{
                .x = x,
                .y = y + (font.ASCENT_PAD + @floor(@as(f32, @floatFromInt(font.GLYPH_H)) / 2)) * s,
                .w = advance,
                .h = s,
                .color = color,
                .clip = clip,
            });
        }
        return advance;
    }

    /// Platform-shaping counterpart to `buildGlyphRun`: shape `text`
    /// through `stack`, then for each positioned glyph, rasterize it (at
    /// the subpixel variant matching its fractional pen position — see
    /// `text_stack.SubpixelVariant.forX`) into `self.atlas` on demand
    /// (`Atlas.insertGlyph`, idempotent per (glyph_id, variant) — see that
    /// method's doc comment) and emit one `GlyphPrimitive` sampling that
    /// region. Returns the total advance, like `buildGlyphRun` does.
    fn buildGlyphRunPlatform(self: *Builder, stack: *const TextStack, text: []const u8, x: f32, y: f32, shape_opts: text_stack_mod.ShapeOptions, color: Color, opts: RunOpts, clip: ClipRect) !f32 {
        const k = self.scale;
        const drawn_size = (shape_opts.size orelse DEFAULT_SIZE) * k;
        // Glyphs are placed on whole target pixels, then expressed in layout
        // units, so the scaled instance lands exactly on those pixels.
        const left = @floor(x * k);
        const run = try self.lettersOf(stack, text, x * k - left, shape_opts);
        const baseline = if (run.baseline) |b| @round((y + b) * k) else @round(y * k) + font.ASCENT_PAD * font.scaleFor(shape_opts.size) * k;
        const layer = try self.scene.lastLayer();
        try layer.glyphs.ensureUnusedCapacity(self.scene.allocator, run.letters.len);
        for (run.letters) |l| layer.glyphs.appendAssumeCapacity(.{
            .x = (left + l.x) / k,
            .y = (baseline + l.y) / k,
            .w = @as(f32, @floatFromInt(l.at.w)) / k,
            .h = @as(f32, @floatFromInt(l.at.h)) / k,
            .uv = .{ .u0 = 0, .v0 = 0, .u1 = 0, .v1 = 0 },
            .atlas_key = l.key,
            .region = l.at,
            .color = color,
            .clip = clip,
            .paint = self.scene.paint,
        });
        for (run.colored) |l| try self.scene.pushRect(.{
            .x = (left + l.x) / k,
            .y = (baseline + l.y) / k,
            .w = l.w / k,
            .h = l.h / k,
            // Its own colors, but as faint as the text around it.
            .color = .{ .a = color.a },
            .picture = .{ .id = l.picture, .uv = .{ .u0 = 0, .v0 = 0, .u1 = 1, .v1 = 1 } },
            .clip = clip,
        });
        const pen_x = x + run.advance;
        const thickness = @max(1, @round(drawn_size / 14)) / k;
        if (opts.underline) {
            try self.scene.pushRect(.{ .x = x, .y = (baseline + @round(drawn_size * 0.12)) / k, .w = pen_x - x, .h = thickness, .color = color, .clip = clip });
        }
        if (opts.strikethrough) {
            try self.scene.pushRect(.{ .x = x, .y = (baseline - @round(drawn_size * 0.27)) / k, .w = pen_x - x, .h = thickness, .color = color, .clip = clip });
        }
        return pen_x - x;
    }

    fn placedLetter(l: pictures_mod.Pictures.Letter, x: f32, y: f32, size: f32) Atlas.Run.Colored {
        return .{ .x = x + l.left * size, .y = y - l.top * size, .w = l.width * size, .h = l.height * size, .picture = l.id };
    }

    /// The letters of a text that begins this far into a pixel.
    fn lettersOf(self: *Builder, stack: *const TextStack, text: []const u8, phase: f32, o: text_stack_mod.ShapeOptions) !Atlas.Run {
        const k = self.scale;
        const look = [_]u32{ @bitCast(phase), @bitCast(k), @bitCast(o.size orelse -1), @bitCast(o.line_height orelse -1), o.family, o.look() };
        const hash = std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(&look)), text);
        if (self.atlas.keep_runs) if (self.atlas.findRun(hash)) |known| return known;

        const glyphs = try stack.shapeLine(self.ctx.arena, text, o);
        const drawn_size = (o.size orelse DEFAULT_SIZE) * k;
        var letters: std.ArrayList(Atlas.Run.Letter) = .empty;
        var colored: std.ArrayList(Atlas.Run.Colored) = .empty;
        const pictures = if (self.motion) |m| m.pictures else null;
        try letters.ensureTotalCapacity(self.ctx.arena, glyphs.len);
        var pen: f32 = 0;
        var whole = true;
        for (glyphs) |g| {
            defer pen += g.advance;
            const at = text_stack_mod.SubpixelVariant.split(phase + (pen + g.x_offset) * k);
            const key = atlas_mod.Key.forGlyphId(g.glyph_id, @intFromEnum(at.variant), drawn_size, o.look());
            const color_key = pictures_mod.Pictures.letterKey(g.glyph_id, drawn_size);
            const known: ?pictures_mod.Pictures.Letter = if (pictures) |all| all.letters.get(color_key) else null;
            if (known) |l| {
                try colored.append(self.ctx.arena, placedLetter(l, phase + (pen + g.x_offset) * k, g.y_offset * k, drawn_size));
                continue;
            }
            const r = self.atlas.regions.get(key) orelse miss: {
                const bitmap = stack.rasterizeGlyph(self.ctx.arena, g.glyph_id, .{ .size = drawn_size, .weight = o.weight, .italic = o.italic, .family = o.family }, at.variant) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    error.RasterizeFailed => {
                        whole = false;
                        continue;
                    },
                };
                if (bitmap.per_em > 0) {
                    if (pictures) |all| try colored.append(self.ctx.arena, placedLetter(try all.addLetter(color_key, bitmap), phase + (pen + g.x_offset) * k, g.y_offset * k, drawn_size));
                    continue;
                }
                break :miss self.atlas.insert(key, bitmap.width, bitmap.height, bitmap.bitmap, bitmap.bearing_x, bitmap.bearing_y) catch |err| switch (err) {
                    error.InvalidGlyphSize => {
                        whole = false;
                        continue;
                    },
                    else => return err,
                };
            };
            if (r.w == 0 or r.h == 0) continue;
            letters.appendAssumeCapacity(.{ .x = at.pixel + r.bearing_x, .y = @round(g.y_offset * k) - r.bearing_y, .key = key, .at = r });
        }
        const run: Atlas.Run = .{ .letters = letters.items, .colored = colored.items, .advance = pen, .baseline = stack.measureLine("", o).baseline, .scene = 0 };
        if (self.atlas.keep_runs and whole) try self.atlas.insertRun(hash, run);
        return run;
    }

    fn buildInput(self: *Builder, node: *RenderNode, rect: ComputedLayout, clip: ClipRect) !void {
        // Its own background and border, if any, are already in the scene.
        if (node.look.background == null) if (self.ctx.resolveToken(.surface_raised, &.{})) |raised| {
            try self.scene.pushRect(.{ .x = rect.x, .y = rect.y, .w = rect.width, .h = rect.height, .color = Color.from(raised), .clip = clip });
        };
        if (node.look.border == null) {
            const border = self.ctx.resolveToken(.border, &.{}) orelse paint.FALLBACK_BORDER;
            try self.pushStrokeRect(rect, 1, Color.from(border), clip, 0, 0);
        }
        _, const color = self.ctx.inputText(node);
        const view = try @import("../field.zig").View.build(self.ctx.arena, node, self.text_stack, self.ctx.core.editorFor(node.id));
        const c = view.clip;
        const inner_clip = clip.intersect(c.x, c.y, c.width, c.height);
        for (view.marks) |mark| {
            const r = mark.rect;
            try self.scene.pushRect(.{ .x = @round(r.x), .y = r.y, .w = r.width, .h = r.height, .color = Color.from(self.ctx.markColor(mark)), .clip = inner_clip });
        }
        const opts = layout_mod.baseOptions(self.text_stack, node);
        for (view.lines) |line| {
            if (line.y + view.line_height <= c.y or line.y >= c.y + c.height) continue;
            _ = try self.buildGlyphRunDispatch(line.shown(), view.x, line.y, opts, Color.from(color), .{ .bold = opts.weight.heavy() }, inner_clip);
        }
    }
};

/// Build a `Scene` from an already-laid-out tree — the GPU-path analogue of
/// `paint.paint()`. `viewport_w`/`viewport_h` only affect `clear_color`
/// resolution's arena lifetime bookkeeping (the surface color itself
/// doesn't depend on size); pass the same dimensions the layout was
/// computed for.
pub fn buildScene(allocator: Allocator, core: *ViewerCore, root: ?*RenderNode, atlas: *Atlas) !Scene {
    return buildSceneWithStack(allocator, core, root, atlas, null);
}

/// Build a scene with an optional shaping engine. The renderer checks
/// the atlas revision at submission and updates its texture if necessary.
pub fn buildSceneWithStack(allocator: Allocator, core: *ViewerCore, root: ?*RenderNode, atlas: *Atlas, text_stack: ?*const TextStack) !Scene {
    return buildSceneScaled(allocator, core, root, atlas, text_stack, 1);
}

/// `scale` is target pixels per layout unit. The scene stays in layout units,
/// but a stack's glyphs are drawn at the target's resolution.
pub fn buildSceneScaled(allocator: Allocator, core: *ViewerCore, root: ?*RenderNode, atlas: *Atlas, text_stack: ?*const TextStack, scale: f32) !Scene {
    return buildLayers(allocator, core, &.{root}, atlas, text_stack, scale, null, null);
}

/// Emit each overlay after all preceding glyphs. Resolve UVs only once,
/// after every layer has had a chance to grow the same atlas.
/// `window` is set for an app that owns its window: elements outside it are
/// skipped, and surfaces are left for the app to draw.
pub fn buildLayers(allocator: Allocator, core: *ViewerCore, roots: []const ?*RenderNode, atlas: *Atlas, text_stack: ?*const TextStack, scale: f32, window: ?ComputedLayout, motion: ?Motion) !Scene {
    const fonts = if (text_stack) |stack| stack.font_context orelse stack.ptr else null;
    if (motion) |m| if (m.pictures) |all| if (all.tidy(fonts)) try atlas.reset();
    try atlas.begin(fonts);
    return assemble(allocator, core, roots, atlas, text_stack, scale, window, motion, false) catch |err| switch (err) {
        error.AtlasFull => {
            // Repack just the live scene. In particular, continuous zoom and
            // user font changes cannot grow the texture without bound.
            try atlas.reset();
            return assemble(allocator, core, roots, atlas, text_stack, scale, window, motion, true);
        },
        else => return err,
    };
}

/// What changes over time, for elements that are in `index`.
/// `owners` has what each root is declared in, if it is declared in another one.
pub const Motion = struct { animator: *Animator, index: *const std.AutoHashMap(u32, *RenderNode), owners: []const ?*RenderNode, clips: []const ?ComputedLayout = &.{}, pictures: ?*pictures_mod.Pictures = null, effects: ?*effects_mod.Effects = null };

fn assemble(allocator: Allocator, core: *ViewerCore, roots: []const ?*RenderNode, atlas: *Atlas, text_stack: ?*const TextStack, scale: f32, window: ?ComputedLayout, motion: ?Motion, crowded: bool) !Scene {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var ctx = Ctx{ .arena = arena_state.allocator(), .core = core, .text_stack = text_stack };

    const surface = ctx.resolveToken(.surface, &.{}) orelse paint.FALLBACK_SURFACE;
    var scene = Scene{ .allocator = allocator, .clear_color = Color.from(surface) };
    errdefer scene.deinit();

    var builder = Builder{ .ctx = ctx, .atlas = atlas, .scene = &scene, .text_stack = text_stack, .scale = scale, .embedded = window != null, .crowded = crowded };
    if (window) |w| {
        builder.window = ClipRect.FULL.intersect(w.x, w.y, w.width, w.height);
        builder.page = builder.window;
    }
    if (motion) |m| {
        builder.animator = m.animator;
        builder.motion = m;
        builder.homes = try ctx.arena.alloc(?animator_mod.Home, m.owners.len);
        @memset(builder.homes, null);
        const w = window orelse ComputedLayout{};
        m.animator.begin(.{ w.width, w.height });
    }
    for (roots, 0..) |root, i| {
        if (root) |r| {
            try scene.layers.append(allocator, .{});
            if (motion != null) builder.home = builder.homes[i];
            const clip = if (motion) |m| (if (i < m.clips.len) m.clips[i] else null) else null;
            try builder.build(r, if (clip) |c| ClipRect.FULL.intersect(c.x, c.y, c.width, c.height) else ClipRect.FULL);
        }
    }
    if (motion) |m| {
        m.animator.sweep(m.index);
        try builder.leave();
        if (m.effects) |all| all.sweep();
    }
    for (scene.layers.items) |*layer| {
        for (layer.rects.items) |*r| if (r.mask) |*m| if (m.key) |key| {
            var uv = atlas.lookupUvFor(key).?;
            const x = 1 / @as(f32, @floatFromInt(atlas.width));
            const y = 1 / @as(f32, @floatFromInt(atlas.height));
            uv = .{ .u0 = uv.u0 + x, .v0 = uv.v0 + y, .u1 = uv.u1 - x, .v1 = uv.v1 - y };
            m.uv = uv;
        };
        for (layer.glyphs.items) |*g| {
            if (g.region) |at| g.uv = atlas.uvOf(at) else if (g.atlas_key) |key| g.uv = atlas.lookupUvFor(key).?;
        }
    }
    return scene;
}

// ── Tests ──────────────────────────────────────────────────────────

const testing = std.testing;
const layout_engine_mod = layout_mod;

fn noopEmit(ctx: ?*anyopaque, msg: viewer_core_mod.OutMessage) void {
    _ = ctx;
    _ = msg;
}

fn makeNode(allocator: Allocator, id: u32, node_type: types.NodeType, props: types.NodeProps) !*RenderNode {
    const node = try allocator.create(RenderNode);
    node.* = try RenderNode.init(allocator, id, node_type, props);
    return node;
}

test "buildScene on a null root produces an empty scene with a resolved clear color" {
    const a = testing.allocator;
    var core = try ViewerCore.init(a, noopEmit, null);
    defer core.deinit();
    var atlas = try Atlas.build(a, 128);
    defer atlas.deinit();

    var scene = try buildScene(a, &core, null, &atlas);
    defer scene.deinit();

    const c = scene.counts();
    try testing.expectEqual(@as(usize, 0), c.rects);
    try testing.expectEqual(@as(usize, 0), c.glyphs);
}

test "buildScene emits one rect for a background box and glyph quads for its text child" {
    const a = testing.allocator;
    var core = try ViewerCore.init(a, noopEmit, null);
    defer core.deinit();
    var atlas = try Atlas.build(a, 128);
    defer atlas.deinit();

    var engine = layout_engine_mod.LayoutEngine.init(a);
    defer engine.deinit();

    const child = try makeNode(a, 2, .text, .{ .content = "Hi", .color = .{ .literal = "#112233" } });
    var root = try makeNode(a, 1, .box, .{ .direction = .column, .background = .{ .literal = "#ffffff" } });
    defer {
        root.deinit();
        a.destroy(root);
    }
    try root.addChild(child);

    var result = try engine.layout(root, 100, 50);
    result.deinit(a);

    var scene = try buildScene(a, &core, root, &atlas);
    defer scene.deinit();

    const c = scene.counts();
    try testing.expectEqual(@as(usize, 1), c.rects); // just the background
    try testing.expectEqual(@as(usize, 2), c.glyphs); // 'H', 'i'
}

test "scroll node clips its children's primitives" {
    const a = testing.allocator;
    var core = try ViewerCore.init(a, noopEmit, null);
    defer core.deinit();
    var atlas = try Atlas.build(a, 128);
    defer atlas.deinit();

    var engine = layout_engine_mod.LayoutEngine.init(a);
    defer engine.deinit();

    const child = try makeNode(a, 2, .box, .{ .background = .{ .literal = "#ff0000" }, .width = .{ .number = 500 }, .height = .{ .number = 10 } });
    var root = try makeNode(a, 1, .scroll, .{ .width = .{ .number = 20 }, .height = .{ .number = 20 } });
    defer {
        root.deinit();
        a.destroy(root);
    }
    try root.addChild(child);

    var result = try engine.layout(root, 20, 20);
    result.deinit(a);

    var scene = try buildScene(a, &core, root, &atlas);
    defer scene.deinit();

    try testing.expectEqual(@as(usize, 1), scene.layers.items.len);
    const r = scene.layers.items[0].rects.items[0];
    // Clip must be intersected down to the scroll viewport, not left FULL.
    try testing.expect(r.clip.x1 <= 20);
    try testing.expect(r.clip.y1 <= 20);
}

test "bold text emits two offset glyph quads per character" {
    const a = testing.allocator;
    var core = try ViewerCore.init(a, noopEmit, null);
    defer core.deinit();
    var atlas = try Atlas.build(a, 128);
    defer atlas.deinit();

    var engine = layout_engine_mod.LayoutEngine.init(a);
    defer engine.deinit();

    var root = try makeNode(a, 1, .text, .{ .content = "A", .weight = .bold });
    defer {
        root.deinit();
        a.destroy(root);
    }
    var result = try engine.layout(root, 40, 20);
    result.deinit(a);

    var scene = try buildScene(a, &core, root, &atlas);
    defer scene.deinit();

    try testing.expectEqual(@as(usize, 2), scene.counts().glyphs);
    const g0 = scene.layers.items[0].glyphs.items[0];
    const g1 = scene.layers.items[0].glyphs.items[1];
    try testing.expectEqual(g0.y, g1.y);
    try testing.expectEqual(g0.x + 1, g1.x);
}

test "letters kept from earlier scenes are those of a fresh one" {
    const Toy = struct {
        fn measure(_: *anyopaque, text: []const u8, o: text_stack_mod.ShapeOptions) text_stack_mod.LineMetrics {
            return .{ .width = @as(f32, @floatFromInt(text.len)) * (o.size orelse 14) * 0.53, .line_height = 18, .baseline = 13.4 };
        }
        fn shape(_: *anyopaque, a: Allocator, text: []const u8, o: text_stack_mod.ShapeOptions) Allocator.Error![]text_stack_mod.ShapedGlyph {
            const out = try a.alloc(text_stack_mod.ShapedGlyph, text.len);
            for (out, text, 0..) |*g, ch, i| g.* = .{ .glyph_id = ch, .cluster = @intCast(i), .x_offset = 0, .y_offset = if (ch == 'e') 0.6 else 0, .advance = (o.size orelse 14) * 0.53 };
            return out;
        }
        fn raster(_: *anyopaque, a: Allocator, id: u32, _: text_stack_mod.ShapeOptions, variant: text_stack_mod.SubpixelVariant) text_stack_mod.TextStack.RasterizeError!text_stack_mod.RasterizedGlyph {
            const side: u32 = if (id == ' ') 0 else 3 + id % 5 + @intFromEnum(variant);
            const bitmap = try a.alloc(u8, side * side);
            @memset(bitmap, 200);
            return .{ .width = side, .height = side, .bitmap = bitmap, .bearing_x = 0.25, .bearing_y = 7 };
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var core = try ViewerCore.init(testing.allocator, noopEmit, null);
    defer core.deinit();
    var atlas = try Atlas.build(testing.allocator, 128);
    defer atlas.deinit();
    var nothing: u8 = 0;
    const stack: TextStack = .{ .kind = .platform, .ptr = &nothing, .measureLineFn = Toy.measure, .shapeLineFn = Toy.shape, .rasterizeGlyphFn = Toy.raster };
    var random = std.Random.DefaultPrng.init(11);
    const r = random.random();
    const words = [_][]const u8{ "Wide shelf", "Lamp", "north east", "12.5", "" };
    for (0..400) |round| {
        const root = try makeNode(a, 1, .text, .{ .content = words[r.uintLessThan(usize, words.len)], .size = @floatFromInt(10 + r.uintLessThan(u32, 4)), .weight = if (r.boolean()) .bold else .normal, .decoration = if (r.boolean()) .underline else null });
        root.computed_layout = .{ .x = r.float(f32) * 90, .y = r.float(f32) * 90, .width = 300, .height = 40 };
        const scale = ([_]f32{ 1, 1.25, 2 })[r.uintLessThan(usize, 3)];
        // Now and then all is forgotten, as with new fonts.
        if (round % 97 == 0) atlas.invalidate = true;
        _ = try buildSceneScaled(a, &core, root, &atlas, &stack, scale);
        const kept = try buildSceneScaled(a, &core, root, &atlas, &stack, scale);
        atlas.keep_runs = false;
        const fresh = try buildSceneScaled(a, &core, root, &atlas, &stack, scale);
        atlas.keep_runs = true;
        const x = kept.layers.items[0];
        const y = fresh.layers.items[0];
        try testing.expectEqualDeep(y.glyphs.items, x.glyphs.items);
        try testing.expectEqualDeep(y.rects.items, x.rects.items);
    }
    try testing.expect(atlas.runs.count() > 3);
    // Texts that are no longer drawn do not stay forever.
    const revision = atlas.revision;
    for (0..70) |_| try atlas.begin(&nothing);
    atlas.most_runs = 0;
    try atlas.begin(&nothing);
    try testing.expectEqual(0, atlas.runs.count());
    try testing.expectEqual(revision, atlas.revision);
}
