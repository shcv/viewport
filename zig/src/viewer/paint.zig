// paint.zig — Paint pass: walks a laid-out RenderTree and paints it into
// an RGBA Framebuffer.
//
// Mirrors ../../../src/viewer/native/viewer.ts's `paintNode`/`paintText`/
// `paintInput`/`runPaint` (background/border rects, wrapped/aligned text
// with per-run styling, input fields, separators, image/canvas alt-text).
// Deterministic: no time, no randomness — the same tree always paints to
// the same bytes (see the "paint determinism" test below).
//
// Colors are literals or slots. Slots resolve with the element's states
// (hover, pressed, disabled, ...), which is how controls are styled.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const layout_mod = @import("layout.zig");
const raster = @import("raster.zig");
const font = @import("font.zig");
const slots_mod = @import("../core/slots.zig");
const viewer_core_mod = @import("viewer_core.zig");
const text_stack_mod = @import("text_stack.zig");
const field = @import("field.zig");
const TextStack = text_stack_mod.TextStack;

const RenderNode = types.RenderNode;
const ComputedLayout = types.ComputedLayout;
const TextRun = types.TextRun;
const Framebuffer = raster.Framebuffer;
const RGBA = raster.RGBA;
const ViewerCore = viewer_core_mod.ViewerCore;
const TokenSlot = slots_mod.TokenSlot;

pub const FALLBACK_SURFACE: RGBA = .{ .r = 255, .g = 255, .b = 255, .a = 1 };
pub const FALLBACK_TEXT: RGBA = .{ .r = 20, .g = 20, .b = 20, .a = 1 };
pub const FALLBACK_MUTED: RGBA = .{ .r = 130, .g = 130, .b = 130, .a = 1 };
/// The keyboard focus outline, outside the element.
pub const FOCUS_GAP: f32 = 1;
pub const FOCUS_WIDTH: f32 = 2;
pub const FALLBACK_BORDER: RGBA = .{ .r = 160, .g = 160, .b = 160, .a = 1 };

/// Shared per-paint resolution context: arena for scratch allocations plus
/// the `ViewerCore` slot table. Exposed (`pub`) so `gpu/scene.zig` can reuse
/// the exact same state/token/color-ref resolution — and, by walking the
/// tree with the same helpers, the same node visiting order — as this CPU
/// paint pass. The GPU scene builder is the "collect primitives" analogue
/// of `paintNode` below; keeping this one canonical implementation means
/// the two backends can't drift on *how* a color or state resolves, only on
/// *where the result goes* (framebuffer pixels vs. scene primitives).
pub const Ctx = struct {
    arena: Allocator,
    core: *ViewerCore,
    /// `null` (default): every text paint below goes through
    /// `raster.Framebuffer.drawText` — the embedded bitmap font, unchanged
    /// from before this field existed, byte-identical goldens. Set (via
    /// `paint()`'s `text_stack` parameter — see `viewer.zig`'s
    /// `Viewer.setTextStack`) to rasterize through a `PlatformStack`
    /// instead: FreeType-rendered antialiased coverage bitmaps blitted via
    /// `Framebuffer.drawGlyphBitmap`.
    text_stack: ?*const TextStack = null,

    pub fn scrollBarColor(self: *Ctx) RGBA {
        var c = self.resolveToken(.text_secondary, &.{}) orelse FALLBACK_MUTED;
        c.a *= 0.5;
        return c;
    }

    pub fn statesFor(self: *Ctx, node: *const RenderNode) []const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        self.core.statesFor(node.id, node.props.states orelse &.{}, &out, self.arena) catch return &.{};
        return out.items;
    }

    pub fn resolveToken(self: *Ctx, token: TokenSlot, states: []const []const u8) ?RGBA {
        return self.slotColor(@intFromEnum(token), states);
    }

    /// The outline of an element reached by keyboard. The viewer draws it, so
    /// no app can forget it.
    pub fn focusRing(self: *Ctx, node: *const RenderNode, states: []const []const u8) ?RGBA {
        // One with an active part, such as a cell, leaves the ring to that. The
        // app gives the part this state, as it cannot have the focus itself.
        if (node.extra.collection) |c| if (c.active != 0) return null;
        if (node.props.interactive == null and node.node_type != .input and node.props.states == null) return null;
        var focused = false;
        for (states) |s| {
            if (std.mem.eql(u8, s, "disabled")) return null;
            focused = focused or std.mem.eql(u8, s, "focus-visible");
        }
        return if (focused) self.resolveToken(.focus_ring, &.{}) orelse FALLBACK_TEXT else null;
    }

    /// Text and color to show in an input: its value, or its placeholder.
    pub fn inputText(self: *Ctx, node: *const RenderNode) struct { []const u8, RGBA } {
        const value = if (self.core.editorFor(node.id)) |ed| ed.display().text else node.props.value orelse "";
        const states = self.statesFor(node);
        const own = if (node.look.color) |ref| self.resolveColorRef(ref, states) else null;
        if (value.len == 0) {
            const muted = self.resolveToken(.text_secondary, &.{}) orelse FALLBACK_MUTED;
            const disabled = for (states) |s| {
                if (std.mem.eql(u8, s, "disabled")) break true;
            } else false;
            return .{ node.props.placeholder orelse "", if (disabled) own orelse muted else muted };
        }
        return .{ value, own orelse self.resolveToken(.text_primary, &.{}) orelse FALLBACK_TEXT };
    }

    pub fn markColor(self: *Ctx, mark: field.Mark) RGBA {
        if (mark.kind == .caret) return self.resolveToken(.text_primary, &.{}) orelse FALLBACK_TEXT;
        var accent = self.resolveToken(.accent, &.{}) orelse FALLBACK_TEXT;
        if (mark.kind == .selection) accent.a *= 0.3;
        return accent;
    }

    pub fn resolveColorRef(self: *Ctx, ref: types.ColorRef, states: []const []const u8) ?RGBA {
        return switch (ref) {
            .literal => |s| raster.toRGBA(s),
            .slot => |slot| self.slotColor(slot, states),
        };
    }

    /// Elements share a few looks, so each is worked out once per change to
    /// the slots. The key ignores the order of the states, as slots do.
    fn slotColor(self: *Ctx, slot: u32, states: []const []const u8) ?RGBA {
        const core = self.core;
        if (core.colors_revision != core.slots.revision) {
            core.colors.clearRetainingCapacity();
            core.colors_revision = core.slots.revision;
        }
        var key = std.hash.int(@as(u64, slot) << 8 | @intFromEnum(core.slots.contrast_algorithm));
        for (states) |s| key +%= std.hash.Wyhash.hash(1, s);
        if (core.colors.get(key)) |known| return known;
        const resolved = core.slots.resolve(self.arena, slot, states) catch return null;
        const color = if (resolved == .string) raster.toRGBA(resolved.string) else null;
        core.colors.put(core.allocator, key, color) catch {};
        return color;
    }
};

/// Paint `root` (already laid out — `node.computed_layout` must be set,
/// e.g. via `LayoutEngine.layout`) into `fb`. `fb` is cleared to the
/// resolved SURFACE token (or a white fallback) before painting.
pub fn paint(allocator: Allocator, core: *ViewerCore, root: ?*RenderNode, fb: *Framebuffer) !void {
    return paintWithStack(allocator, core, root, fb, null);
}

/// `paint`, but rasterizing text through `text_stack` when non-null (the
/// platform-mode CPU paint path — see `Ctx.text_stack`'s doc comment).
/// `paint()` is `paintWithStack(..., null)`, so every existing call site
/// keeps its exact current behavior.
pub fn paintWithStack(allocator: Allocator, core: *ViewerCore, root: ?*RenderNode, fb: *Framebuffer, text_stack: ?*const TextStack) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var ctx = Ctx{ .arena = arena_state.allocator(), .core = core, .text_stack = text_stack };

    const surface = ctx.resolveToken(.surface, &.{}) orelse FALLBACK_SURFACE;
    fb.clear(surface);
    if (root) |r| try paintNode(&ctx, r, fb);
}

fn paintShape(ctx: *Ctx, s: types.Shape, rect: types.ComputedLayout, ink: @import("shape.zig").Ink, color: RGBA, fb: *Framebuffer) !void {
    const shape_mod = @import("shape.zig");
    const fit: shape_mod.Fit = .in(s, rect.width, rect.height);
    const b = shape_mod.bounds(s, fit) orelse return;
    const more = 1 + ink.reach();
    const x = @round(rect.x);
    const y = @round(rect.y);
    // From the top left of the element, but only what is in the picture.
    const x0 = @max(@floor(b[0] - more), -x);
    const y0 = @max(@floor(b[1] - more), -y);
    const x1 = @min(@ceil(b[2] + more), @as(f32, @floatFromInt(fb.width)) - x);
    const y1 = @min(@ceil(b[3] + more), @as(f32, @floatFromInt(fb.height)) - y);
    if (x1 <= x0 or y1 <= y0) return;
    const w: u32 = @intFromFloat(x1 - x0);
    const h: u32 = @intFromFloat(y1 - y0);
    fb.drawGlyphBitmap(x + x0, y + y0, w, h, try shape_mod.cover(ctx.arena, s, fit, ink, .{ x0, y0 }, w, h), color, .shape);
}

fn paintNode(ctx: *Ctx, node: *RenderNode, fb: *Framebuffer) !void {
    const rect = node.computed_layout orelse return;
    if (rect.width <= 0 or rect.height <= 0) return;

    const radius = node.look.border_radius orelse 0;
    const states = ctx.statesFor(node);
    const shape = node.extra.shape;
    fb.corners = types.Corners.bits(node.look.corners);
    if (shape) |s| {
        if (node.look.shadow) |shadow| if (ctx.resolveColorRef(shadow.color, states)) |c| {
            var there = rect;
            there.x += shadow.x;
            there.y += shadow.y;
            try paintShape(ctx, s, there, if (shadow.blur > 0) .{ .glow = shadow.blur } else .fill, c, fb);
        };
        if (node.look.background) |ref| if (ctx.resolveColorRef(ref, states)) |c| try paintShape(ctx, s, rect, .fill, c, fb);
        if (node.look.border) |b| {
            const c = if (b.color) |ref| ctx.resolveColorRef(ref, states) orelse FALLBACK_BORDER else FALLBACK_BORDER;
            const width = b.along();
            if (width > 0) try paintShape(ctx, s, rect, .{ .stroke = width }, c, fb);
        }
    }
    if (shape == null) if (node.look.shadow) |shadow| if (ctx.resolveColorRef(shadow.color, states)) |c| {
        fb.fillShadow(rect.x + shadow.x, rect.y + shadow.y, rect.width, rect.height, radius, shadow.blur, c);
    };
    if (shape == null) if (node.look.background) |ref| {
        if (ctx.resolveColorRef(ref, states)) |bg| {
            if (node.stroke_axis) |axis| {
                fb.strokeSegment(rect.x, rect.y, rect.width, rect.height, axis, bg);
            } else if (radius > 0) {
                const line = if (node.look.border) |b| b.even() orelse 0 else 0;
                const solid = line > 0 and (if (node.look.border.?.color) |c| (ctx.resolveColorRef(c, states) orelse FALLBACK_BORDER) else FALLBACK_BORDER).a >= 1;
                if (solid) fb.fillInsideBorder(rect.x, rect.y, rect.width, rect.height, radius, line, bg) else fb.fillRoundedRect(rect.x, rect.y, rect.width, rect.height, radius, bg);
            } else {
                fb.fillRect(rect.x, rect.y, rect.width, rect.height, bg);
            }
        }
    };
    if (shape == null) if (node.look.border) |b| border: {
        const bc = if (b.color) |c| (ctx.resolveColorRef(c, states) orelse FALLBACK_BORDER) else FALLBACK_BORDER;
        const bw = b.even() orelse {
            for (b.lines(rect.x, rect.y, rect.width, rect.height)) |l| if (l[2] > 0 and l[3] > 0) fb.fillRect(l[0], l[1], l[2], l[3], bc);
            break :border;
        };
        if (bw == 0) break :border;
        if (radius > 0) {
            fb.strokeRoundedRect(rect.x, rect.y, rect.width, rect.height, radius, bw, bc);
        } else {
            fb.strokeRect(rect.x, rect.y, rect.width, rect.height, bw, bc);
        }
    };

    fb.corners = 0;

    switch (node.node_type) {
        .text => try paintText(ctx, node, fb, rect),
        .separator => {
            const c = ctx.resolveToken(.border, &.{}) orelse FALLBACK_BORDER;
            fb.fillRect(rect.x, rect.y + @floor(rect.height / 2), rect.width, 1, c);
        },
        .input => try paintInput(ctx, node, fb, rect),
        .image, .canvas => image: {
            if (types.Picture.builtin(node.props.picture)) |icon| {
                const icons = @import("icons.zig");
                const side = icons.pixels(@min(rect.width, rect.height));
                const size: f32 = @floatFromInt(side);
                const tint = if (node.look.color) |ref| ctx.resolveColorRef(ref, states) else null;
                fb.drawGlyphBitmap(rect.x + @floor((rect.width - size) / 2), rect.y + @floor((rect.height - size) / 2), side, side, try icons.draw(ctx.arena, icon, side), tint orelse FALLBACK_TEXT, .ink);
                break :image;
            }
            if (node.node_type == .canvas and node.children.items.len != 0) break :image;
            const alt = node.props.name orelse (if (node.node_type == .canvas) "[canvas]" else "[image]");
            fb.strokeRect(rect.x, rect.y, rect.width, rect.height, 1, FALLBACK_BORDER);
            fb.pushClip(rect.x, rect.y, rect.width, rect.height);
            _ = fb.drawText(rect.x + 3, rect.y + 3, alt, node.look.size, FALLBACK_MUTED, .{});
            fb.popClip();
        },
        .box, .scroll => {},
    }

    if (node.node_type == .scroll or node.node_type == .canvas) {
        fb.pushClip(rect.x, rect.y, rect.width, rect.height);
        for (node.children.items) |child| try paintNode(ctx, child, fb);
        for (layout_mod.scrollBars(node)) |bar| if (bar) |b| fb.fillRoundedRect(b.x, b.y, b.width, b.height, layout_mod.SCROLL_BAR / 2, ctx.scrollBarColor());
        fb.popClip();
    } else {
        for (node.children.items) |child| try paintNode(ctx, child, fb);
    }

    if (ctx.focusRing(node, states)) |c| {
        const d = FOCUS_GAP + FOCUS_WIDTH;
        if (shape) |s| return paintShape(ctx, s, rect, .{ .ring = .{ FOCUS_GAP, d } }, c, fb);
        fb.corners = types.Corners.bits(node.look.corners);
        defer fb.corners = 0;
        fb.strokeRoundedRect(rect.x - d, rect.y - d, rect.width + 2 * d, rect.height + 2 * d, outerRadius(node, d), FOCUS_WIDTH, c);
    }
}

/// The radius of a line this far around an element. A cut corner grows less, to
/// stay as far away as the sides.
pub fn outerRadius(node: *const RenderNode, d: f32) f32 {
    const radius = node.look.border_radius orelse 0;
    const c = node.look.corners orelse return radius + d;
    const cut = c.top_left == .cut or c.top_right == .cut or c.bottom_right == .cut or c.bottom_left == .cut;
    return radius + if (cut and radius > 0) d * (2 - std.math.sqrt2) else d;
}

pub const RunStyle = struct { color: RGBA, underline: bool, strikethrough: bool };

/// Style for one run, falling back to the node's own text props for
/// anything the run doesn't override (mirrors ../../../src/viewer/native/
/// viewer.ts's `runPaint`). Pass a zero-value `TextRun` for a node with
/// no `runs` array — its `.color`/`.weight`/`.decoration` being null
/// means "use node.props" exactly as if there were no per-run override.
pub fn runPaint(ctx: *Ctx, node: *const RenderNode, run: TextRun) RunStyle {
    const states = ctx.statesFor(node);
    const color: ?RGBA = if (run.color) |cref|
        ctx.resolveColorRef(cref, states)
    else if (node.look.color) |ref|
        ctx.resolveColorRef(ref, states)
    else
        null;

    const decoration = run.decoration orelse node.look.decoration;
    return .{
        .color = color orelse FALLBACK_TEXT,
        .underline = decoration == .underline,
        .strikethrough = decoration == .strikethrough,
    };
}

fn paintText(ctx: *Ctx, node: *RenderNode, fb: *Framebuffer, rect: ComputedLayout) !void {
    const block = try layout_mod.Paragraph.build(ctx.arena, ctx.text_stack, node, rect.width);
    fb.pushClip(rect.x, rect.y, rect.width, rect.height);
    defer fb.popClip();

    var y = rect.y;
    for (block.lines) |line| {
        var x = @round(rect.x + line.x);
        for (line.segments) |seg| {
            const style = runPaint(ctx, node, seg.run);
            const opts = @import("paragraph.zig").withRun(block.options, seg.run);
            if (ctx.text_stack) |stack| {
                const w = try drawTextThroughStack(ctx, stack, fb, x, y, seg.text, opts, style.color);
                const size = opts.size orelse 14;
                const baseline = @round(y + (stack.measureLine("", opts).baseline orelse size));
                const thickness = @max(1, @round(size / 14));
                if (style.underline) fb.fillRect(x, baseline + @round(size * 0.12), w, thickness, style.color);
                if (style.strikethrough) fb.fillRect(x, baseline - @round(size * 0.27), w, thickness, style.color);
                x += w;
            } else {
                x += fb.drawText(x, y, seg.text, opts.size, style.color, .{
                    .bold = opts.weight.heavy(),
                    .underline = style.underline,
                    .strikethrough = style.strikethrough,
                });
            }
        }
        y += block.line_height;
        if (y >= rect.y + rect.height) break;
    }
}

/// Platform-mode text paint: shape `text` through `stack`, rasterize each
/// glyph (subpixel variant chosen by the glyph's fractional pen position —
/// see `text_stack.SubpixelVariant.forX`), and blit via
/// `Framebuffer.drawGlyphBitmap`. Returns the total advance, like
/// `drawText` does, so callers can chain runs on one line the same way.
fn drawTextThroughStack(ctx: *Ctx, stack: *const TextStack, fb: *Framebuffer, x: f32, y: f32, text: []const u8, opts: text_stack_mod.ShapeOptions, color: raster.RGBA) !f32 {
    const glyphs = try stack.shapeLine(ctx.arena, text, opts);
    const baseline = if (stack.measureLine("", opts).baseline) |b| @round(y + b) else @round(y) + font.ASCENT_PAD * font.scaleFor(opts.size);
    var pen_x = x;
    for (glyphs) |g| {
        defer pen_x += g.advance;
        const at = text_stack_mod.SubpixelVariant.split(pen_x + g.x_offset);
        const bitmap = stack.rasterizeGlyph(ctx.arena, g.glyph_id, opts, at.variant) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.RasterizeFailed => continue,
        };
        if (bitmap.width == 0 or bitmap.height == 0) continue;
        fb.drawGlyphBitmap(at.pixel + bitmap.bearing_x, baseline - bitmap.bearing_y + @round(g.y_offset), bitmap.width, bitmap.height, bitmap.bitmap, color, .ink);
    }
    return pen_x - x;
}

fn paintInput(ctx: *Ctx, node: *RenderNode, fb: *Framebuffer, rect: ComputedLayout) !void {
    // Its own background and border, if any, are already painted.
    if (node.look.background == null) if (ctx.resolveToken(.surface_raised, &.{})) |raised| {
        fb.fillRect(rect.x, rect.y, rect.width, rect.height, raised);
    };
    if (node.look.border == null) {
        const border = ctx.resolveToken(.border, &.{}) orelse FALLBACK_BORDER;
        fb.strokeRect(rect.x, rect.y, rect.width, rect.height, 1, border);
    }
    _, const color = ctx.inputText(node);
    const view = try field.View.build(ctx.arena, node, ctx.text_stack, ctx.core.editorFor(node.id));
    const clip = view.clip;
    fb.pushClip(clip.x, clip.y, clip.width, clip.height);
    defer fb.popClip();
    for (view.marks) |mark| {
        const r = mark.rect;
        fb.fillRect(@round(r.x), r.y, r.width, r.height, ctx.markColor(mark));
    }
    const opts = layout_mod.baseOptions(ctx.text_stack, node);
    for (view.lines) |line| {
        if (line.y + view.line_height <= clip.y or line.y >= clip.y + clip.height) continue;
        if (ctx.text_stack) |stack| {
            _ = try drawTextThroughStack(ctx, stack, fb, view.x, line.y, line.shown(), opts, color);
        } else {
            _ = fb.drawText(view.x, line.y, line.shown(), node.look.size, color, .{});
        }
    }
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

test "paint clears the framebuffer to the resolved SURFACE token" {
    const a = testing.allocator;
    var core = try ViewerCore.init(a, noopEmit, null);
    defer core.deinit();

    var fb = try Framebuffer.init(a, 10, 10);
    defer fb.deinit();

    try paint(a, &core, null, &fb);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const resolved = try core.slots.resolve(arena.allocator(), @intFromEnum(TokenSlot.surface), &.{});
    const expected = raster.toRGBA(resolved.string).?;
    try testing.expectEqual(expected.r, fb.data[0]);
    try testing.expectEqual(expected.g, fb.data[1]);
    try testing.expectEqual(expected.b, fb.data[2]);
}

test "paint is deterministic: rendering the same tree twice yields identical bytes" {
    const a = testing.allocator;
    var core = try ViewerCore.init(a, noopEmit, null);
    defer core.deinit();

    var engine = layout_engine_mod.LayoutEngine.init(a);
    defer engine.deinit();

    // `root.deinit()` below recursively frees children it owns, so `child`
    // must not also be deferred separately once addChild transfers it.
    const child = try makeNode(a, 2, .text, .{ .content = "hello", .color = .{ .literal = "#112233" } });
    var root = try makeNode(a, 1, .box, .{ .direction = .column, .background = .{ .literal = "#ffffff" } });
    defer {
        root.deinit();
        a.destroy(root);
    }
    try root.addChild(child);

    var result1 = try engine.layout(root, 100, 50);
    result1.deinit(a);

    var fb1 = try Framebuffer.init(a, 100, 50);
    defer fb1.deinit();
    try paint(a, &core, root, &fb1);

    var result2 = try engine.layout(root, 100, 50);
    result2.deinit(a);

    var fb2 = try Framebuffer.init(a, 100, 50);
    defer fb2.deinit();
    try paint(a, &core, root, &fb2);

    try testing.expectEqualSlices(u8, fb1.data, fb2.data);
}

test "paint golden hash: a small tree renders to a known checksum" {
    // If font glyphs, layout constants, or default theme colors change,
    // this hash will change too — that's expected. Recompute it by
    // printing `hash` before the assertion and pasting the new value.
    const a = testing.allocator;
    var core = try ViewerCore.init(a, noopEmit, null);
    defer core.deinit();

    var engine = layout_engine_mod.LayoutEngine.init(a);
    defer engine.deinit();

    // `root.deinit()` below recursively frees children it owns (see note
    // in the determinism test above).
    const children = [_]*RenderNode{
        try makeNode(a, 2, .text, .{ .content = "Hi", .weight = .bold }),
        try makeNode(a, 3, .separator, .{}),
    };
    var root = try makeNode(a, 1, .box, .{ .direction = .column, .padding = .{ .uniform = 2 } });
    defer {
        root.deinit();
        a.destroy(root);
    }
    for (children) |c| try root.addChild(c);

    var result = try engine.layout(root, 40, 20);
    result.deinit(a);

    var fb = try Framebuffer.init(a, 40, 20);
    defer fb.deinit();
    try paint(a, &core, root, &fb);

    const hash = std.hash.Wyhash.hash(0, fb.data);
    try testing.expectEqual(@as(u64, 0xb7953d3affe64e22), hash);
}

test "explicit border literal overrides the fallback border color" {
    const a = testing.allocator;
    var core = try ViewerCore.init(a, noopEmit, null);
    defer core.deinit();

    var engine = layout_engine_mod.LayoutEngine.init(a);
    defer engine.deinit();

    var root = try makeNode(a, 1, .box, .{
        .width = .{ .number = 10 },
        .height = .{ .number = 10 },
        .border = .{ .width = .{ .uniform = 1 }, .color = .{ .literal = "#ff0000" } },
    });
    defer {
        root.deinit();
        a.destroy(root);
    }
    var result = try engine.layout(root, 10, 10);
    result.deinit(a);

    var fb = try Framebuffer.init(a, 10, 10);
    defer fb.deinit();
    try paint(a, &core, root, &fb);

    // Top-left pixel is inside the 1px border stroke.
    try testing.expectEqual(@as(u8, 255), fb.data[0]);
    try testing.expectEqual(@as(u8, 0), fb.data[1]);
    try testing.expectEqual(@as(u8, 0), fb.data[2]);
}
