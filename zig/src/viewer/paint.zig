// paint.zig — Paint pass: walks a laid-out RenderTree and paints it into
// an RGBA Framebuffer.
//
// Mirrors ../../../src/viewer/native/viewer.ts's `paintNode`/`paintText`/
// `paintInput`/`runPaint` (background/border rects, wrapped/aligned text
// with per-run styling, input fields, separators, image/canvas alt-text).
// Deterministic: no time, no randomness — the same tree always paints to
// the same bytes (see the "paint determinism" test below).
//
// Token-color fallback: unlike the TS reference — where `node.props.color`
// /`.background`/`.border.color` may be *either* a literal string or a
// numeric slot ref, resolved through `SlotTable.resolveProp` — Zig's
// `NodeProps` color fields are plain `?[]const u8`: there is no slot-ref
// union wired for per-node props yet (see zig/CLAUDE.md). So this pass
// treats those fields as literal-or-absent, exactly matching what
// `resolveProp` degrades to on a literal string in the TS reference; the
// *fallback* constants (FALLBACK_TEXT, FALLBACK_BORDER, …) are themselves
// plain constants in the TS source too, not token lookups, so behavior is
// unchanged for the common case. Only `NodeProps.runs[].color` gets true
// slot-ref resolution (via the new `types.ColorRef` union — additive,
// see core/types.zig), and only token-slot lookups that were *already*
// token-based in the TS reference (surface, border, surface-raised,
// text-primary, text-secondary) resolve through `SlotTable` here too.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const layout_mod = @import("layout.zig");
const raster = @import("raster.zig");
const font = @import("font.zig");
const text_runs = @import("../core/text_runs.zig");
const slots_mod = @import("../core/slots.zig");
const viewer_core_mod = @import("viewer_core.zig");
const text_stack_mod = @import("text_stack.zig");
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

    pub fn statesFor(self: *Ctx, node: *const RenderNode) []const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        self.core.statesFor(node.id, node.props.states orelse &.{}, &out, self.arena) catch return &.{};
        return out.items;
    }

    pub fn resolveToken(self: *Ctx, token: TokenSlot, states: []const []const u8) ?RGBA {
        const resolved = self.core.slots.resolve(self.arena, @intFromEnum(token), states) catch return null;
        if (resolved != .string) return null;
        return raster.toRGBA(resolved.string);
    }

    pub fn resolveColorRef(self: *Ctx, ref: types.ColorRef, states: []const []const u8) ?RGBA {
        return switch (ref) {
            .literal => |s| raster.toRGBA(s),
            .slot => |slot| blk: {
                const resolved = self.core.slots.resolve(self.arena, slot, states) catch break :blk null;
                break :blk if (resolved == .string) raster.toRGBA(resolved.string) else null;
            },
        };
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

fn paintNode(ctx: *Ctx, node: *RenderNode, fb: *Framebuffer) !void {
    const rect = node.computed_layout orelse return;
    if (rect.width <= 0 or rect.height <= 0) return;

    // Background/border: literal-only (see module doc comment above).
    const radius = node.props.border_radius orelse 0;
    if (node.props.background) |bg_lit| {
        if (raster.toRGBA(bg_lit)) |bg| {
            if (radius > 0) {
                fb.fillRoundedRect(rect.x, rect.y, rect.width, rect.height, radius, bg);
            } else {
                fb.fillRect(rect.x, rect.y, rect.width, rect.height, bg);
            }
        }
    }
    if (node.props.border) |b| {
        const bc = if (b.color) |c| (raster.toRGBA(c) orelse FALLBACK_BORDER) else FALLBACK_BORDER;
        const bw = b.width orelse 1;
        if (radius > 0) {
            fb.strokeRoundedRect(rect.x, rect.y, rect.width, rect.height, radius, bw, bc);
        } else {
            fb.strokeRect(rect.x, rect.y, rect.width, rect.height, bw, bc);
        }
    }

    switch (node.node_type) {
        .text => try paintText(ctx, node, fb, rect),
        .separator => {
            const c = ctx.resolveToken(.border, &.{}) orelse FALLBACK_BORDER;
            fb.fillRect(rect.x, rect.y + @floor(rect.height / 2), rect.width, 1, c);
        },
        .input => try paintInput(ctx, node, fb, rect),
        .image, .canvas => {
            const alt = node.props.alt_text orelse (if (node.node_type == .canvas) "[canvas]" else "[image]");
            fb.strokeRect(rect.x, rect.y, rect.width, rect.height, 1, FALLBACK_BORDER);
            fb.pushClip(rect.x, rect.y, rect.width, rect.height);
            _ = fb.drawText(rect.x + 3, rect.y + 3, alt, node.props.size, FALLBACK_MUTED, .{});
            fb.popClip();
        },
        .box, .scroll => {},
    }

    if (node.node_type == .scroll) {
        fb.pushClip(rect.x, rect.y, rect.width, rect.height);
        for (node.children.items) |child| try paintNode(ctx, child, fb);
        fb.popClip();
    } else {
        for (node.children.items) |child| try paintNode(ctx, child, fb);
    }
}

pub const RunStyle = struct { color: RGBA, bold: bool, underline: bool, strikethrough: bool };

/// Style for one run, falling back to the node's own text props for
/// anything the run doesn't override (mirrors ../../../src/viewer/native/
/// viewer.ts's `runPaint`). Pass a zero-value `TextRun` for a node with
/// no `runs` array — its `.color`/`.weight`/`.decoration` being null
/// means "use node.props" exactly as if there were no per-run override.
pub fn runPaint(ctx: *Ctx, node: *const RenderNode, run: TextRun) RunStyle {
    const states = ctx.statesFor(node);
    const color: ?RGBA = if (run.color) |cref|
        ctx.resolveColorRef(cref, states)
    else if (node.props.color) |lit|
        raster.toRGBA(lit)
    else
        null;

    const weight = run.weight orelse node.props.weight;
    const decoration = run.decoration orelse node.props.decoration;
    return .{
        .color = color orelse FALLBACK_TEXT,
        .bold = weight == .bold,
        .underline = decoration == .underline,
        .strikethrough = decoration == .strikethrough,
    };
}

fn paintText(ctx: *Ctx, node: *RenderNode, fb: *Framebuffer, rect: ComputedLayout) !void {
    const content = try text_runs.textOf(ctx.arena, node.props);
    if (content.len == 0) return;
    const size = node.props.size;
    const scale = font.scaleFor(size);
    const lines = try layout_mod.wrapTextWithOffsets(ctx.arena, content, rect.width, size);

    fb.pushClip(rect.x, rect.y, rect.width, rect.height);
    defer fb.popClip();

    var y = rect.y;
    for (lines) |line| {
        var x = rect.x;
        const align_center = node.props.text_align == .center;
        const align_right = node.props.text_align == .right;
        const line_w = if (ctx.text_stack) |stack| stack.measureLine(line.text, .{ .size = size }).width else font.textWidth(line.text, scale);
        if (align_center or align_right) {
            const slack = rect.width - line_w;
            x += if (align_center) @max(0, slack / 2) else @max(0, slack);
        }
        x = @round(x);

        if (node.props.runs) |runs| {
            const segs = try text_runs.sliceRuns(ctx.arena, runs, line.start, line.start + line.text.len);
            for (segs) |seg| {
                const style = runPaint(ctx, node, seg.run);
                if (ctx.text_stack) |stack| {
                    x += try drawTextThroughStack(ctx, stack, fb, x, y, seg.text, size, style.color);
                } else {
                    x += fb.drawText(x, y, seg.text, size, style.color, .{
                        .bold = style.bold,
                        .underline = style.underline,
                        .strikethrough = style.strikethrough,
                    });
                }
            }
        } else {
            const style = runPaint(ctx, node, .{ .text = "" });
            if (ctx.text_stack) |stack| {
                _ = try drawTextThroughStack(ctx, stack, fb, x, y, line.text, size, style.color);
            } else {
                _ = fb.drawText(x, y, line.text, size, style.color, .{
                    .bold = style.bold,
                    .underline = style.underline,
                    .strikethrough = style.strikethrough,
                });
            }
        }

        y += (if (ctx.text_stack) |stack| stack.measureLine(line.text, .{ .size = size }).line_height else font.LINE_HEIGHT * scale);
        if (y > rect.y + rect.height) break;
    }
}

/// Platform-mode text paint: shape `text` through `stack`, rasterize each
/// glyph (subpixel variant chosen by the glyph's fractional pen position —
/// see `text_stack.SubpixelVariant.forX`), and blit via
/// `Framebuffer.drawGlyphBitmap`. Returns the total advance, like
/// `drawText` does, so callers can chain runs on one line the same way.
fn drawTextThroughStack(ctx: *Ctx, stack: *const TextStack, fb: *Framebuffer, x: f32, y: f32, text: []const u8, size: ?f32, color: raster.RGBA) !f32 {
    const glyphs = try stack.shapeLine(ctx.arena, text, .{ .size = size });
    var pen_x = x;
    const top = @round(y) + font.ASCENT_PAD * font.scaleFor(size);
    for (glyphs) |g| {
        const gx = pen_x + g.x_offset;
        const variant = text_stack_mod.SubpixelVariant.forX(gx);
        const raster_glyph = stack.rasterizeGlyph(ctx.arena, g.glyph_id, .{ .size = size }, variant) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.RasterizeFailed => {
                pen_x += g.advance;
                continue;
            },
        };
        if (raster_glyph.width > 0 and raster_glyph.height > 0) {
            fb.drawGlyphBitmap(gx + raster_glyph.bearing_x, top - raster_glyph.bearing_y + g.y_offset, raster_glyph.width, raster_glyph.height, raster_glyph.bitmap, color);
        }
        pen_x += g.advance;
    }
    return pen_x - x;
}

fn paintInput(ctx: *Ctx, node: *RenderNode, fb: *Framebuffer, rect: ComputedLayout) !void {
    if (ctx.resolveToken(.surface_raised, &.{})) |raised| {
        fb.fillRect(rect.x, rect.y, rect.width, rect.height, raised);
    }
    const border = ctx.resolveToken(.border, &.{}) orelse FALLBACK_BORDER;
    fb.strokeRect(rect.x, rect.y, rect.width, rect.height, 1, border);

    const value = node.props.value orelse "";
    const display = if (value.len > 0) value else (node.props.placeholder orelse "");
    const color: RGBA = blk: {
        if (value.len > 0) {
            if (node.props.color) |lit| {
                if (raster.toRGBA(lit)) |c| break :blk c;
            }
            if (ctx.resolveToken(.text_primary, &.{})) |c| break :blk c;
            break :blk FALLBACK_TEXT;
        }
        if (ctx.resolveToken(.text_secondary, &.{})) |c| break :blk c;
        break :blk FALLBACK_MUTED;
    };

    fb.pushClip(rect.x + 1, rect.y + 1, rect.width - 2, rect.height - 2);
    _ = fb.drawText(rect.x + 5, rect.y + 3, display, node.props.size, color, .{});
    fb.popClip();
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
    node.* = RenderNode.init(allocator, id, node_type, props);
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
    const child = try makeNode(a, 2, .text, .{ .content = "hello", .color = "#112233" });
    var root = try makeNode(a, 1, .box, .{ .direction = .column, .background = "#ffffff" });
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
        .border = .{ .width = 1, .color = "#ff0000" },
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
