// ansi_render.zig — ANSI terminal renderer.
//
// Mirrors ../../../src/viewer/ansi/viewer.ts's grid-based `TerminalBuffer`
// approach at the same fidelity level: each node gets a rect from a
// *simplified* non-flex layout (row = equal-width split across children;
// column = stacking by `estimateNodeHeight`) — not the real flex
// `LayoutEngine` used by the framebuffer/native path. This is a
// deliberate port of the TS ANSI viewer's own (lower-fidelity) box
// splitting, not an upgrade to full flex — see zig/CLAUDE.md.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const color_mod = @import("../core/color.zig");
const text_runs = @import("../core/text_runs.zig");
const viewer_core_mod = @import("viewer_core.zig");
const slots_mod = @import("../core/slots.zig");

const RenderNode = types.RenderNode;
const NodeProps = types.NodeProps;
const TextRun = types.TextRun;
const ViewerCore = viewer_core_mod.ViewerCore;

const ESC = "\x1b[";
const RESET = ESC ++ "0m";
const BOLD = ESC ++ "1m";
const DIM = ESC ++ "2m";
const ITALIC = ESC ++ "3m";
const UNDERLINE = ESC ++ "4m";
const STRIKETHROUGH = ESC ++ "9m";

/// A terminal has bold, normal and dim.
fn weightStyle(weight: ?types.FontWeight) []const u8 {
    const w = weight orelse return "";
    return if (w.heavy()) BOLD else if (@intFromEnum(w) < 400) DIM else "";
}

fn charLen(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

fn truncateChars(text: []const u8, max_chars: usize) []const u8 {
    if (max_chars == 0) return text[0..0];
    var it = (std.unicode.Utf8View.init(text) catch return text).iterator();
    var count: usize = 0;
    var end: usize = 0;
    while (it.nextCodepointSlice()) |ch| {
        if (count >= max_chars) break;
        end += ch.len;
        count += 1;
    }
    return text[0..end];
}

// ── Named-color + SGR helpers ───────────────────────────────────────

const NAMED_COLORS = .{
    .{ "red", [3]u8{ 255, 0, 0 } },
    .{ "green", [3]u8{ 0, 128, 0 } },
    .{ "blue", [3]u8{ 0, 0, 255 } },
    .{ "white", [3]u8{ 255, 255, 255 } },
    .{ "black", [3]u8{ 0, 0, 0 } },
    .{ "yellow", [3]u8{ 255, 255, 0 } },
    .{ "cyan", [3]u8{ 0, 255, 255 } },
    .{ "magenta", [3]u8{ 255, 0, 255 } },
    .{ "gray", [3]u8{ 128, 128, 128 } },
    .{ "grey", [3]u8{ 128, 128, 128 } },
    .{ "orange", [3]u8{ 255, 165, 0 } },
};

fn namedColor(name: []const u8) ?[3]u8 {
    inline for (NAMED_COLORS) |entry| {
        if (std.ascii.eqlIgnoreCase(entry[0], name)) return entry[1];
    }
    return null;
}

fn to255(v: f64) u8 {
    return @intFromFloat(@max(0.0, @min(255.0, @round(v * 255.0))));
}

fn rgbOf(color_str: []const u8) ?[3]u8 {
    if (namedColor(color_str)) |rgb| return rgb;
    const c = color_mod.parseColor(color_str) orelse return null;
    const srgb = color_mod.colorToSrgb(c);
    return .{ to255(srgb.r), to255(srgb.g), to255(srgb.b) };
}

fn fg(arena: Allocator, color_str: []const u8) []const u8 {
    const rgb = rgbOf(color_str) orelse return "";
    return std.fmt.allocPrint(arena, "{s}38;2;{d};{d};{d}m", .{ ESC, rgb[0], rgb[1], rgb[2] }) catch "";
}

fn bg(arena: Allocator, color_str: []const u8) []const u8 {
    const rgb = rgbOf(color_str) orelse return "";
    return std.fmt.allocPrint(arena, "{s}48;2;{d};{d};{d}m", .{ ESC, rgb[0], rgb[1], rgb[2] }) catch "";
}

/// Composite a possibly-translucent color over an opaque backdrop.
/// Terminals have no transparency: alpha slot values must be flattened
/// against the inherited background.
fn flattenAlpha(arena: Allocator, color_str: []const u8, backdrop: ?[]const u8) []const u8 {
    const c = color_mod.parseColor(color_str) orelse return color_str;
    if (c.alpha >= 1) return color_str;

    var buf: [16]u8 = undefined;
    const back = if (backdrop) |b| color_mod.parseColor(b) else null;
    if (back == null) {
        const opaque_c = color_mod.Color{ .l = c.l, .c = c.c, .h = c.h, .alpha = 1 };
        const formatted = color_mod.formatColor(opaque_c, &buf);
        return arena.dupe(u8, formatted) catch color_str;
    }
    const a_srgb = color_mod.colorToSrgb(c);
    const b_srgb = color_mod.colorToSrgb(back.?);
    const t = c.alpha;
    const blended = color_mod.srgbToColor(
        a_srgb.r * t + b_srgb.r * (1 - t),
        a_srgb.g * t + b_srgb.g * (1 - t),
        a_srgb.b * t + b_srgb.b * (1 - t),
        1.0,
    );
    const formatted = color_mod.formatColor(blended, &buf);
    return arena.dupe(u8, formatted) catch color_str;
}

// ── Cell-based terminal buffer ──────────────────────────────────────

const Cell = struct {
    ch: []const u8 = " ",
    style: []const u8 = "",
};

const TerminalBuffer = struct {
    width: u32,
    height: u32,
    cells: [][]Cell,

    fn init(arena: Allocator, width: u32, height: u32) !TerminalBuffer {
        const cells = try arena.alloc([]Cell, height);
        for (cells) |*row| {
            row.* = try arena.alloc(Cell, width);
            for (row.*) |*c| c.* = .{};
        }
        return .{ .width = width, .height = height, .cells = cells };
    }

    fn set(self: *TerminalBuffer, x: i32, y: i32, ch: []const u8, style: []const u8) void {
        if (x < 0 or y < 0) return;
        const xu: usize = @intCast(x);
        const yu: usize = @intCast(y);
        if (xu >= self.width or yu >= self.height) return;
        self.cells[yu][xu] = .{ .ch = ch, .style = style };
    }

    fn writeString(self: *TerminalBuffer, x: i32, y: i32, text: []const u8, style: []const u8) usize {
        var col = x;
        var it = (std.unicode.Utf8View.init(text) catch return 0).iterator();
        while (it.nextCodepointSlice()) |ch| {
            if (col >= @as(i32, @intCast(self.width))) break;
            if (col >= 0) self.set(col, y, ch, style);
            col += 1;
        }
        return @intCast(col - x);
    }

    fn drawHLine(self: *TerminalBuffer, x: i32, y: i32, width: i32, ch: []const u8, style: []const u8) void {
        var i: i32 = 0;
        while (i < width) : (i += 1) self.set(x + i, y, ch, style);
    }

    fn drawVLine(self: *TerminalBuffer, x: i32, y: i32, height: i32, ch: []const u8, style: []const u8) void {
        var i: i32 = 0;
        while (i < height) : (i += 1) self.set(x, y + i, ch, style);
    }

    fn fillRect(self: *TerminalBuffer, x: i32, y: i32, w: i32, h: i32, style: []const u8) void {
        var dy: i32 = 0;
        while (dy < h) : (dy += 1) {
            var dx: i32 = 0;
            while (dx < w) : (dx += 1) self.set(x + dx, y + dy, " ", style);
        }
    }

    fn drawBox(self: *TerminalBuffer, x: i32, y: i32, w: i32, h: i32, style: []const u8) void {
        if (w < 2 or h < 2) return;
        self.set(x, y, "\u{250c}", style);
        self.set(x + w - 1, y, "\u{2510}", style);
        self.set(x, y + h - 1, "\u{2514}", style);
        self.set(x + w - 1, y + h - 1, "\u{2518}", style);
        self.drawHLine(x + 1, y, w - 2, "\u{2500}", style);
        self.drawHLine(x + 1, y + h - 1, w - 2, "\u{2500}", style);
        self.drawVLine(x, y + 1, h - 2, "\u{2502}", style);
        self.drawVLine(x + w - 1, y + 1, h - 2, "\u{2502}", style);
    }

    fn isBlankLine(line: []const u8) bool {
        var i: usize = 0;
        while (i < line.len) {
            if (line[i] == 0x1b) {
                i += 1;
                if (i < line.len and line[i] == '[') {
                    i += 1;
                    while (i < line.len and line[i] != 'm') i += 1;
                    if (i < line.len) i += 1;
                }
                continue;
            }
            if (line[i] != ' ' and line[i] != '\t') return false;
            i += 1;
        }
        return true;
    }

    fn render(self: *const TerminalBuffer, arena: Allocator) ![]u8 {
        var line_strs: std.ArrayList([]const u8) = .empty;
        for (self.cells) |row| {
            var line: std.ArrayList(u8) = .empty;
            var last_style: []const u8 = "";
            for (row) |cell| {
                if (!std.mem.eql(u8, cell.style, last_style)) {
                    if (last_style.len > 0) try line.appendSlice(arena, RESET);
                    if (cell.style.len > 0) try line.appendSlice(arena, cell.style);
                    last_style = cell.style;
                }
                try line.appendSlice(arena, cell.ch);
            }
            if (last_style.len > 0) try line.appendSlice(arena, RESET);
            try line_strs.append(arena, try line.toOwnedSlice(arena));
        }
        var end = line_strs.items.len;
        while (end > 0 and isBlankLine(line_strs.items[end - 1])) end -= 1;
        return try std.mem.join(arena, "\n", line_strs.items[0..end]);
    }
};

// ── Layout rectangle ────────────────────────────────────────────────

const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

// ── Renderer ─────────────────────────────────────────────────────────

const Ctx = struct {
    arena: Allocator,
    core: *ViewerCore,

    fn statesFor(self: *Ctx, node: *const RenderNode) []const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        self.core.statesFor(node.id, node.props.states orelse &.{}, &out, self.arena) catch return &.{};
        return out.items;
    }

    fn resolveColorRef(self: *Ctx, ref: types.ColorRef, states: []const []const u8) ?[]const u8 {
        return switch (ref) {
            .literal => |s| s,
            .slot => |slot| blk: {
                const resolved = self.core.slots.resolve(self.arena, slot, states) catch break :blk null;
                break :blk if (resolved == .string) resolved.string else null;
            },
        };
    }
};

/// Render `root` into a `cols` × `rows` character grid, returning the
/// caller-owned ANSI escape string (no trailing blank lines).
pub fn renderTree(allocator: Allocator, core: *ViewerCore, root: ?*RenderNode, cols: u32, rows: u32) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ctx = Ctx{ .arena = arena, .core = core };
    var buf = try TerminalBuffer.init(arena, @max(1, cols), @max(1, rows));

    if (root) |r| {
        try renderNode(&ctx, r, &buf, .{ .x = 0, .y = 0, .w = @intCast(buf.width), .h = @intCast(buf.height) }, "", null);
    }

    const rendered = try buf.render(arena);
    return try allocator.dupe(u8, rendered);
}

fn nodeStyle(ctx: *Ctx, node: *const RenderNode) []const u8 {
    var style: std.ArrayList(u8) = .empty;
    style.appendSlice(ctx.arena, weightStyle(node.look.weight)) catch {};
    if (node.look.italic orelse false) style.appendSlice(ctx.arena, ITALIC) catch {};
    const decoration = node.look.decoration orelse .none;
    if (decoration == .underline) style.appendSlice(ctx.arena, UNDERLINE) catch {} else if (decoration == .strikethrough) style.appendSlice(ctx.arena, STRIKETHROUGH) catch {};
    if (node.look.color) |ref| if (ctx.resolveColorRef(ref, ctx.statesFor(node))) |c| style.appendSlice(ctx.arena, fg(ctx.arena, c)) catch {};
    return style.toOwnedSlice(ctx.arena) catch "";
}

/// Per-run style, falling back to the node's own text props for anything
/// the run doesn't override.
fn runStyle(ctx: *Ctx, node: *const RenderNode, run: TextRun) []const u8 {
    var style: std.ArrayList(u8) = .empty;
    const weight = run.weight orelse node.look.weight orelse .normal;
    const italic = if (run.italic) |i| i else (node.look.italic orelse false);
    const decoration = run.decoration orelse node.look.decoration orelse .none;

    style.appendSlice(ctx.arena, weightStyle(weight)) catch {};
    if (italic) style.appendSlice(ctx.arena, ITALIC) catch {};
    if (decoration == .underline) style.appendSlice(ctx.arena, UNDERLINE) catch {} else if (decoration == .strikethrough) style.appendSlice(ctx.arena, STRIKETHROUGH) catch {};

    const states = ctx.statesFor(node);
    const color = if (run.color orelse node.look.color) |ref| ctx.resolveColorRef(ref, states) else null;
    if (color) |c| style.appendSlice(ctx.arena, fg(ctx.arena, c)) catch {};

    return style.toOwnedSlice(ctx.arena) catch "";
}

fn renderNode(ctx: *Ctx, node: *RenderNode, buf: *TerminalBuffer, rect: Rect, inherited_bg: []const u8, backdrop: ?[]const u8) Allocator.Error!void {
    if (rect.w <= 0 or rect.h <= 0) return;

    var bg_style: []const u8 = inherited_bg;
    var bg_color: ?[]const u8 = backdrop;
    if (if (node.look.background) |ref| ctx.resolveColorRef(ref, ctx.statesFor(node)) else null) |background| {
        bg_color = flattenAlpha(ctx.arena, background, backdrop);
        bg_style = bg(ctx.arena, bg_color.?);
        buf.fillRect(rect.x, rect.y, rect.w, rect.h, bg_style);
    }

    const style = try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ bg_style, nodeStyle(ctx, node) });

    switch (node.node_type) {
        .text => renderText(ctx, node, buf, rect, style, bg_style),
        .box => try renderBox(ctx, node, buf, rect, bg_style, bg_color),
        .scroll => try renderScroll(ctx, node, buf, rect, bg_style, bg_color),
        .input => renderInput(node, buf, rect, style),
        .separator => buf.drawHLine(rect.x, rect.y, rect.w, "\u{2500}", style),
        .canvas, .image => {
            const alt = node.props.name orelse (if (node.node_type == .canvas) "[canvas]" else "[image]");
            const clipped = truncateChars(alt, @intCast(@max(0, rect.w)));
            _ = buf.writeString(rect.x, rect.y, clipped, try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ bg_style, DIM }));
        },
    }
}

fn renderText(ctx: *Ctx, node: *RenderNode, buf: *TerminalBuffer, rect: Rect, style: []const u8, bg_style: []const u8) void {
    const text = text_runs.textOf(ctx.arena, node) catch return;
    const runs = node.extra.runs;
    const lines = text_runs.hardLineOffsets(ctx.arena, text) catch return;

    var i: usize = 0;
    while (i < lines.len and i < @as(usize, @intCast(@max(0, rect.h)))) : (i += 1) {
        const start = lines[i].start;
        const end = lines[i].end;
        if (runs) |rs| {
            var x = rect.x;
            const segs = text_runs.sliceRuns(ctx.arena, rs, start, end) catch return;
            for (segs) |seg| {
                const remaining = rect.w - (x - rect.x);
                if (remaining <= 0) break;
                const clipped = truncateChars(seg.text, @intCast(remaining));
                const seg_style = std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ bg_style, runStyle(ctx, node, seg.run) }) catch bg_style;
                const written = buf.writeString(x, rect.y + @as(i32, @intCast(i)), clipped, seg_style);
                x += @intCast(written);
            }
        } else {
            const clipped = truncateChars(text[start..end], @intCast(@max(0, rect.w)));
            _ = buf.writeString(rect.x, rect.y + @as(i32, @intCast(i)), clipped, style);
        }
    }
}

fn renderBox(ctx: *Ctx, node: *RenderNode, buf: *TerminalBuffer, rect: Rect, bg_style: []const u8, bg_color: ?[]const u8) Allocator.Error!void {
    const has_border = if (node.look.border) |b| !std.mem.eql(f32, &b.sides(), &.{ 0, 0, 0, 0 }) else false;
    var inner = rect;

    if (has_border) {
        const border_style: []const u8 = if (node.look.border.?.color) |ref| (if (ctx.resolveColorRef(ref, ctx.statesFor(node))) |c| fg(ctx.arena, c) else "") else "";
        buf.drawBox(rect.x, rect.y, rect.w, rect.h, border_style);
        inner = .{ .x = rect.x + 1, .y = rect.y + 1, .w = @max(0, rect.w - 2), .h = @max(0, rect.h - 2) };
    }

    const pad = getPadding(node);
    inner.x += pad.left;
    inner.y += pad.top;
    inner.w = @max(0, inner.w - pad.left - pad.right);
    inner.h = @max(0, inner.h - pad.top - pad.bottom);

    if (node.children.items.len == 0) return;

    const is_row = (node.look.direction orelse .column) == .row;
    const gap = toCells(@trunc(node.look.gap orelse 0));
    const child_count: i32 = @intCast(node.children.items.len);

    if (is_row) {
        const total_gap = gap * (child_count - 1);
        const child_width = @max(1, @divFloor(inner.w - total_gap, child_count));
        var x = inner.x;
        for (node.children.items) |child| {
            const w = @min(child_width, inner.x + inner.w - x);
            try renderNode(ctx, child, buf, .{ .x = x, .y = inner.y, .w = w, .h = inner.h }, bg_style, bg_color);
            x += child_width + gap;
        }
    } else {
        const child_height = @max(1, @divFloor(inner.h - gap * (child_count - 1), child_count));
        var y = inner.y;
        for (node.children.items) |child| {
            const h = estimateNodeHeight(child, inner.w);
            const alloc_h = @min(h, inner.y + inner.h - y);
            try renderNode(ctx, child, buf, .{ .x = inner.x, .y = y, .w = inner.w, .h = alloc_h }, bg_style, bg_color);
            y += alloc_h + gap;
        }
        _ = child_height;
    }
}

fn renderScroll(ctx: *Ctx, node: *RenderNode, buf: *TerminalBuffer, rect: Rect, bg_style: []const u8, bg_color: ?[]const u8) Allocator.Error!void {
    var y = rect.y;
    for (node.children.items) |child| {
        const h = estimateNodeHeight(child, rect.w);
        if (y + h > rect.y + rect.h) break;
        try renderNode(ctx, child, buf, .{ .x = rect.x, .y = y, .w = rect.w, .h = h }, bg_style, bg_color);
        y += h;
    }
}

fn renderInput(node: *RenderNode, buf: *TerminalBuffer, rect: Rect, style: []const u8) void {
    const value = text_runs.shownValue(node) orelse "";
    const placeholder = node.props.placeholder orelse "";
    const display = if (value.len > 0) value else placeholder;
    const display_style = if (value.len > 0) style else DIM;

    const prefix = "> ";
    _ = buf.writeString(rect.x, rect.y, prefix, DIM);
    const budget: usize = @intCast(@max(0, rect.w - 2));
    _ = buf.writeString(rect.x + 2, rect.y, truncateChars(display, budget), display_style);
}

const Padding = struct { top: i32, right: i32, bottom: i32, left: i32 };

/// A length from an app, which may be any number at all.
fn toCells(v: f32) i32 {
    return if (std.math.isNan(v)) 0 else @intFromFloat(@round(std.math.clamp(v, -10_000, 10_000)));
}

fn getPadding(node: *const RenderNode) Padding {
    const p = node.look.padding orelse return .{ .top = 0, .right = 0, .bottom = 0, .left = 0 };
    // Scale down for terminal (1 unit ≈ 1/8 char), matching the TS ANSI
    // reference exactly (including its asymmetric treatment of `gap`,
    // which is *not* scaled — see renderBox above).
    return switch (p) {
        .uniform => |v| blk: {
            const s = toCells(v / 8);
            break :blk .{ .top = @max(0, s), .right = @max(0, s), .bottom = @max(0, s), .left = @max(0, s) };
        },
        .axis => |a| blk: {
            const py = toCells(a[0] / 8);
            const px = toCells(a[1] / 8);
            break :blk .{ .top = py, .right = px, .bottom = py, .left = px };
        },
        .sides => |s| .{
            .top = toCells(s[0] / 8),
            .right = toCells(s[1] / 8),
            .bottom = toCells(s[2] / 8),
            .left = toCells(s[3] / 8),
        },
    };
}

fn estimateNodeHeight(node: *const RenderNode, width: i32) i32 {
    return switch (node.node_type) {
        .text => blk: {
            var arena_buf: [256]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&arena_buf);
            const text = text_runs.textOf(fba.allocator(), node) catch (node.props.content orelse "");
            var lines: i32 = 1;
            for (text) |c| {
                if (c == '\n') lines += 1;
            }
            break :blk @max(1, lines);
        },
        .separator => 1,
        .input => if (node.props.multiline orelse false) 3 else 1,
        .box => blk: {
            if ((node.look.direction orelse .column) == .row) {
                var m: i32 = 1;
                for (node.children.items) |c| m = @max(m, estimateNodeHeight(c, width));
                break :blk m;
            }
            const gap = toCells(@trunc(node.look.gap orelse 0));
            var sum: i32 = 0;
            for (node.children.items) |c| sum += estimateNodeHeight(c, width) + gap;
            if (node.children.items.len > 0) sum -= gap;
            break :blk if (sum > 0) sum else 1;
        },
        .scroll => blk: {
            var sum: i32 = 0;
            for (node.children.items) |c| sum += estimateNodeHeight(c, width);
            const clipped = @min(sum, 10);
            break :blk if (clipped > 0) clipped else 1;
        },
        .image, .canvas => 1,
    };
}

// ── Tests ──────────────────────────────────────────────────────────

const testing = std.testing;

fn noopEmit(ctx: ?*anyopaque, msg: viewer_core_mod.OutMessage) void {
    _ = ctx;
    _ = msg;
}

fn makeNode(allocator: Allocator, id: u32, node_type: types.NodeType, props: NodeProps) !*RenderNode {
    const node = try allocator.create(RenderNode);
    node.* = try RenderNode.init(allocator, id, node_type, props);
    return node;
}

test "no number from an app can stop the terminal viewer" {
    const a = std.testing.allocator;
    var core = try ViewerCore.init(a, noopEmit, null);
    defer core.deinit();
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 1e30, -1e30, -50 }) |v| {
        const node = try makeNode(a, 1, .box, .{ .gap = v, .padding = .{ .sides = .{ v, 1, v, 2 } } });
        defer {
            node.deinit();
            a.destroy(node);
        }
        for (2..4) |id| try node.addChild(try makeNode(a, @intCast(id), .text, .{ .content = "x" }));
        a.free(try renderTree(a, &core, node, 20, 5));
    }
}

test "renderTree writes plain text into the grid" {
    const a = testing.allocator;
    var core = try ViewerCore.init(a, noopEmit, null);
    defer core.deinit();

    var root = try makeNode(a, 1, .text, .{ .content = "hi" });
    defer {
        root.deinit();
        a.destroy(root);
    }

    const out = try renderTree(a, &core, root, 10, 3);
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "hi") != null);
}

test "renderTree emits distinct SGR sequences for a two-run text node" {
    const a = testing.allocator;
    var core = try ViewerCore.init(a, noopEmit, null);
    defer core.deinit();

    const runs = [_]TextRun{
        .{ .text = "AA", .weight = .bold, .color = .{ .literal = "#ff0000" } },
        .{ .text = "BB", .color = .{ .literal = "#00ff00" } },
    };
    var root = try makeNode(a, 1, .text, .{ .runs = &runs });
    defer {
        root.deinit();
        a.destroy(root);
    }

    const out = try renderTree(a, &core, root, 10, 2);
    defer a.free(out);

    try testing.expect(std.mem.indexOf(u8, out, BOLD) != null);
    try testing.expect(std.mem.indexOf(u8, out, "38;2;255;0;0") != null);
    try testing.expect(std.mem.indexOf(u8, out, "38;2;0;255;0") != null);
    try testing.expect(std.mem.indexOf(u8, out, "AA") != null);
    try testing.expect(std.mem.indexOf(u8, out, "BB") != null);
}

test "renderTree draws a box border" {
    const a = testing.allocator;
    var core = try ViewerCore.init(a, noopEmit, null);
    defer core.deinit();

    var root = try makeNode(a, 1, .box, .{ .border = .{ .width = .{ .uniform = 1 }, .color = .{ .literal = "#ffffff" } } });
    defer {
        root.deinit();
        a.destroy(root);
    }

    const out = try renderTree(a, &core, root, 10, 4);
    defer a.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "\u{250c}") != null);
}

test "renderTree trims trailing blank lines" {
    const a = testing.allocator;
    var core = try ViewerCore.init(a, noopEmit, null);
    defer core.deinit();

    var root = try makeNode(a, 1, .text, .{ .content = "x" });
    defer {
        root.deinit();
        a.destroy(root);
    }

    const out = try renderTree(a, &core, root, 5, 20);
    defer a.free(out);
    try testing.expectEqual(@as(?usize, null), std.mem.indexOf(u8, out, "\n\n"));
    try testing.expect(!std.mem.endsWith(u8, out, "\n"));
}
