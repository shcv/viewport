// layout.zig — Flex layout engine over the RenderTree.
//
// Mirrors ../../../src/viewer/native/layout.ts (the native pixel viewer's
// reference reflow implementation): flex-like main-axis distribution
// (explicit size, else intrinsic measure as basis; positive free space to
// flex children by weight; negative free space shrinks compressible
// children proportionally with a min-content floor — text never
// compresses on the column axis, only box/scroll do), justify/align
// content distribution, padding/gap, and greedy word wrap. Text
// measurement mirrors the native viewer's embedded-bitmap-font metrics
// (ADVANCE=6, LINE_HEIGHT=12 at BASE_SIZE=12, integer scaling) without
// needing the actual glyph bitmaps — only advance/line-height matter for
// layout math.
//
// Memory: LayoutEngine keeps an internal arena for the scratch allocations
// intrinsic measurement needs (per-child size arrays, wrapped lines); it
// is reset at the start of every layout() call. The returned LayoutResult
// (rects/parents/paint order) is allocated from the engine's persistent
// allocator and is the caller's to free via `LayoutResult.deinit`.

const std = @import("std");
const Pictures = @import("pictures.zig").Pictures;
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const text_stack_mod = @import("text_stack.zig");
const font = @import("font.zig");
const text_runs = @import("../core/text_runs.zig");
const TextStack = text_stack_mod.TextStack;
const constraints = @import("constraints.zig");

const RenderNode = types.RenderNode;
const Axis = constraints.Axis;
const Ranges = std.AutoHashMapUnmanaged(u32, constraints.Range);
const ComputedLayout = types.ComputedLayout;
const NodeType = types.NodeType;
const Dimension = types.Dimension;
const Spacing = types.Spacing;

pub const SEPARATOR_HEIGHT: f32 = 5;
const INPUT_PAD_X: f32 = 4;
const INPUT_PAD_Y: f32 = 3;
const INPUT_BORDER: f32 = 1;

// ── Text measurement (embedded bitmap font metrics) ─────────────────

pub const ADVANCE: f32 = 6;
pub const LINE_HEIGHT: f32 = 12;
pub const BASE_SIZE: f32 = 12;

pub fn scaleFor(size: ?f32) f32 {
    const s = size orelse 0;
    if (s <= 0) return 1;
    return @max(1, @round(s / BASE_SIZE));
}

fn charLen(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

pub fn textWidth(text: []const u8, scale: f32) f32 {
    return @as(f32, @floatFromInt(charLen(text))) * ADVANCE * scale;
}

pub const WrappedLine = struct {
    text: []const u8,
    /// Start byte offset (inclusive) of this line within the joined
    /// plain text passed to `wrapTextWithOffsets`.
    start: usize,
};

/// Greedy word wrap, same algorithm as `wrapText`, but also reporting each
/// output line's start offset in `content`. This is what lets a caller with
/// per-run styling (see core/text_runs.zig → sliceRuns) map a wrapped line
/// back onto the runs that cover it, without changing wrap behavior. Lines
/// are allocated from `allocator` (pass an arena — every line is a fresh
/// owned copy, not a borrow of `content`, since wrapping may rejoin words).
pub fn wrapTextWithOffsets(allocator: Allocator, content: []const u8, max_width: f32, size: ?f32) ![]WrappedLine {
    const scale = scaleFor(size);
    const char_w = ADVANCE * scale;
    const cols_f = @floor(max_width / char_w);
    const cols: usize = if (cols_f < 1) 1 else if (cols_f >= @as(f32, @floatFromInt(content.len))) content.len else @intFromFloat(cols_f);

    var out: std.ArrayList(WrappedLine) = .empty;
    var hard_start: usize = 0;
    var hard_it = std.mem.splitScalar(u8, content, '\n');
    while (hard_it.next()) |hard| {
        if (charLen(hard) <= cols) {
            try out.append(allocator, .{ .text = try allocator.dupe(u8, hard), .start = hard_start });
        } else {
            var line: std.ArrayList(u8) = .empty;
            var line_start: usize = hard_start;
            var word_pos: usize = 0;
            var word_it = std.mem.splitScalar(u8, hard, ' ');
            while (word_it.next()) |word| {
                var candidate: std.ArrayList(u8) = .empty;
                if (line.items.len != 0) {
                    try candidate.appendSlice(allocator, line.items);
                    try candidate.append(allocator, ' ');
                }
                try candidate.appendSlice(allocator, word);
                if (charLen(candidate.items) <= cols) {
                    if (line.items.len == 0) line_start = hard_start + word_pos;
                    line.deinit(allocator);
                    line = candidate;
                    word_pos += word.len + 1;
                    continue;
                }
                candidate.deinit(allocator);
                if (line.items.len > 0) {
                    try out.append(allocator, .{ .text = try line.toOwnedSlice(allocator), .start = line_start });
                    line = .empty;
                }
                // A single word longer than the line hard-breaks.
                var rest = word;
                var rest_start = hard_start + word_pos;
                var remaining = charLen(rest);
                while (remaining > cols) {
                    var cut: usize = 0;
                    for (0..cols) |_| {
                        if (cut >= rest.len) break;
                        cut = @min(rest.len, cut + (std.unicode.utf8ByteSequenceLength(rest[cut]) catch 1));
                    }
                    remaining -= cols;
                    try out.append(allocator, .{ .text = try allocator.dupe(u8, rest[0..cut]), .start = rest_start });
                    rest = rest[cut..];
                    rest_start += cut;
                }
                line_start = rest_start;
                try line.appendSlice(allocator, rest);
                word_pos += word.len + 1;
            }
            try out.append(allocator, .{ .text = try line.toOwnedSlice(allocator), .start = line_start });
        }
        hard_start += hard.len + 1; // +1 skips the consumed '\n'
    }
    return out.toOwnedSlice(allocator);
}

/// Greedy word wrap. Explicit '\n' always breaks.
pub fn wrapText(allocator: Allocator, content: []const u8, max_width: f32, size: ?f32) ![][]const u8 {
    const lines = try wrapTextWithOffsets(allocator, content, max_width, size);
    defer allocator.free(lines);
    const out = try allocator.alloc([]const u8, lines.len);
    for (lines, 0..) |l, i| out[i] = l.text;
    return out;
}

pub const TextBlock = struct {
    width: f32,
    height: f32,
    lines: [][]const u8,
};

pub fn measureTextBlock(allocator: Allocator, content: []const u8, max_width: f32, size: ?f32) !TextBlock {
    const lines = try wrapText(allocator, content, max_width, size);
    const scale = scaleFor(size);
    var width: f32 = 0;
    for (lines) |l| width = @max(width, textWidth(l, scale));
    return .{ .width = width, .height = @as(f32, @floatFromInt(lines.len)) * LINE_HEIGHT * scale, .lines = lines };
}

/// Wraps with the stack's own widths when it has them, otherwise with the
/// embedded font's fixed widths. Layout and both painters call this, so they
/// always agree on the lines.
pub fn wrapLines(allocator: Allocator, stack: ?*const TextStack, content: []const u8, max_width: f32, opts: text_stack_mod.ShapeOptions) ![]WrappedLine {
    if (stack) |s| if (s.wrapFn) |wrap| {
        const ranges = try wrap(s.ptr, allocator, content, opts, max_width);
        const lines = try allocator.alloc(WrappedLine, ranges.len);
        for (lines, ranges) |*line, r| line.* = .{ .text = content[r.start..r.end], .start = r.start };
        return lines;
    };
    return wrapTextWithOffsets(allocator, content, max_width, opts.size);
}

pub const Paragraph = @import("paragraph.zig").Paragraph;
/// A node's own text options, before any runs: its face, then its own size and
/// weight on top.
pub fn baseOptions(stack: ?*const TextStack, node: *const RenderNode) text_stack_mod.ShapeOptions {
    return lookOptions(stack, node.look);
}

pub fn lookOptions(stack: ?*const TextStack, look: *const types.Look) text_stack_mod.ShapeOptions {
    const faces = (if (stack) |s| s.faces else null) orelse return .{ .size = look.size, .weight = look.weight orelse .normal, .italic = look.italic orelse false, .line_height = look.line_height };
    const face = faces.get(look.face);
    return .{
        .size = if (look.size) |s| s * faces.scale else face.size,
        .weight = look.weight orelse face.weight,
        .italic = look.italic orelse false,
        .family = face.family,
        .line_height = look.line_height orelse face.line_height,
    };
}

/// `measureTextBlock` with a stack's own widths and line height.
pub fn measureTextBlockWithStack(allocator: Allocator, stack: *const TextStack, content: []const u8, max_width: f32, opts: text_stack_mod.ShapeOptions) !TextBlock {
    const wrapped = try wrapLines(allocator, stack, content, max_width, opts);
    const lines = try allocator.alloc([]const u8, wrapped.len);
    var width: f32 = 0;
    var line_height: f32 = LINE_HEIGHT * scaleFor(opts.size);
    for (lines, wrapped) |*text, line| {
        text.* = line.text;
        const m = stack.measureLine(line.text, opts);
        width = @max(width, m.width);
        line_height = m.line_height;
    }
    // Boxes get whole-number sizes. Rounding down would wrap the text again.
    width = @min(@ceil(width), @max(width, max_width));
    return .{ .width = width, .height = @as(f32, @floatFromInt(lines.len)) * line_height, .lines = lines };
}

// ── Prop helpers ────────────────────────────────────────────────────

/// The size of its own that a shape gives an element without children.
fn drawn(node: *const RenderNode) ?[2]f32 {
    const s = node.extra.shape orelse return null;
    return if (node.children.items.len == 0 and s.width > 0 and s.height > 0) .{ s.width, s.height } else null;
}

const Insets = struct { top: f32, right: f32, bottom: f32, left: f32 };

pub fn insetsOf(node: *const RenderNode) Insets {
    var pad = Insets{ .top = 0, .right = 0, .bottom = 0, .left = 0 };
    if (node.look.padding) |p| {
        switch (p) {
            .uniform => |v| pad = .{ .top = v, .right = v, .bottom = v, .left = v },
            .axis => |a| pad = .{ .top = a[0], .right = a[1], .bottom = a[0], .left = a[1] },
            .sides => |s| pad = .{ .top = s[0], .right = s[1], .bottom = s[2], .left = s[3] },
        }
    }
    const border = node.look.border orelse return pad;
    var lines = border.sides();
    for (&lines) |*w| if (w.* > 0) {
        w.* = @max(1, @round(w.*));
    };
    return .{ .top = pad.top + lines[0], .right = pad.right + lines[1], .bottom = pad.bottom + lines[2], .left = pad.left + lines[3] };
}

/// Resolve a width/height prop (number px or 'N%' of the container).
fn explicitSize(dim: ?Dimension, container: f32) ?f32 {
    const d = dim orelse return null;
    return switch (d) {
        .number => |n| n,
        .string => |s| blk: {
            if (s.len > 0 and s[s.len - 1] == '%') {
                const pct = std.fmt.parseFloat(f32, s[0 .. s.len - 1]) catch break :blk null;
                break :blk (pct / 100.0) * container;
            }
            break :blk null;
        },
    };
}

fn clampAxis(v: f32, min: ?f32, max: ?f32) f32 {
    var r = v;
    if (min) |m| r = @max(r, m);
    if (max) |m| r = @min(r, m);
    return @max(0, r);
}

/// Room around an input's text: its own padding and border, or the defaults.
pub fn inputInsets(node: *const RenderNode) @TypeOf(insetsOf(node)) {
    if (node.look.padding != null) return insetsOf(node);
    const x = INPUT_PAD_X + INPUT_BORDER;
    const y = INPUT_PAD_Y + INPUT_BORDER;
    return .{ .top = y, .right = x, .bottom = y, .left = x };
}

/// Where the text starts. The default is one above the middle, to match the
/// TypeScript reference pixel for pixel.
pub fn inputTextTop(node: *const RenderNode) f32 {
    return if (node.look.padding != null) insetsOf(node).top else INPUT_PAD_Y;
}

fn wraps(node: *const RenderNode) bool {
    return node.node_type == .box and isRow(node) and (node.look.wrap orelse false);
}

/// Width and height of everything a scroll area could show, padding
/// included. After layout.
pub fn contentSize(node: *const RenderNode) [2]f32 {
    const rect = node.computed_layout orelse return .{ 0, 0 };
    const ins = insetsOf(node);
    var right: f32 = 0;
    var bottom: f32 = 0;
    for (node.children.items) |child| if (child.computed_layout) |c| {
        right = @max(right, c.x + c.width);
        bottom = @max(bottom, c.y + c.height);
    };
    const known = node.extra.extent orelse types.Extent{};
    const left = rect.x + ins.left - (node.props.scroll_left orelse 0);
    const top = rect.y + ins.top - (node.props.scroll_top orelse 0);
    return .{
        ins.left + ins.right + if (known.width > 0) known.width else @max(0, right - left),
        ins.top + ins.bottom + if (known.height > 0) known.height else @max(0, bottom - top),
    };
}

pub const SCROLL_BAR = 6;

/// The parts of a scroll area's bars that show where it is, right and bottom.
/// An area that shows everything has none.
pub fn scrollBars(node: *const RenderNode) [2]?ComputedLayout {
    const r = node.computed_layout orelse return .{ null, null };
    if (node.node_type != .scroll) return .{ null, null };
    const size = contentSize(node);
    const start = node.extra.extent orelse types.Extent{};
    var out: [2]?ComputedLayout = .{ null, null };
    if (thumb(r.height, size[1], start.y + (node.props.scroll_top orelse 0))) |t| out[0] = .{ .x = r.x + r.width - SCROLL_BAR - 2, .y = r.y + t[0], .width = SCROLL_BAR, .height = t[1] };
    if (thumb(r.width, size[0], start.x + (node.props.scroll_left orelse 0))) |t| out[1] = .{ .x = r.x + t[0], .y = r.y + r.height - SCROLL_BAR - 2, .width = t[1], .height = SCROLL_BAR };
    return out;
}

/// Which scroll bar of an area a point is on, with a little room around it so
/// that it is easy to hit: 0 for the one that goes down, 1 for across.
pub fn scrollBarAt(node: *const RenderNode, x: f32, y: f32) ?u1 {
    const r = node.computed_layout orelse return null;
    if (x < r.x or y < r.y or x >= r.x + r.width or y >= r.y + r.height) return null;
    const bars = scrollBars(node);
    if (bars[0]) |b| if (x >= b.x - 4 and y >= b.y and y < b.y + b.height) return 0;
    if (bars[1]) |b| if (y >= b.y - 4 and x >= b.x and x < b.x + b.width) return 1;
    return null;
}

/// How far to scroll so that the bar begins at `start`, from the area's edge.
pub fn scrollFor(node: *const RenderNode, axis: u1, start: f32) f64 {
    const r = node.computed_layout orelse return 0;
    const bar = scrollBars(node)[axis] orelse return 0;
    const extent = node.extra.extent orelse types.Extent{};
    const shown, const length, const at = if (axis == 0)
        .{ r.height, bar.height, @as(f64, extent.y) + (node.props.scroll_top orelse 0) }
    else
        .{ r.width, bar.width, @as(f64, extent.x) + (node.props.scroll_left orelse 0) };
    const part = std.math.clamp((start - 2) / @max(1, shown - 4 - length), 0, 1);
    return @as(f64, part) * (contentSize(node)[1 - @as(usize, axis)] - shown) - at;
}

fn thumb(shown: f32, full: f32, at: f32) ?[2]f32 {
    // Rounding alone can make content a unit larger.
    if (!(full > shown + 1) or shown < 24) return null;
    const track = shown - 4;
    const length = std.math.clamp(@round(track * shown / full), 20, track);
    const part = std.math.clamp(at / (full - shown), 0, 1);
    return .{ 2 + @round((track - length) * part), length };
}

fn isRow(node: *const RenderNode) bool {
    return (node.look.direction orelse .column) == .row;
}

// ── Layout result ────────────────────────────────────────────────────

pub const LayoutResult = struct {
    rects: std.AutoHashMap(u32, ComputedLayout),
    parents: std.AutoHashMap(u32, *RenderNode),
    paint_order: std.ArrayList(*RenderNode),

    pub fn deinit(self: *LayoutResult, allocator: Allocator) void {
        self.rects.deinit();
        self.parents.deinit();
        self.paint_order.deinit(allocator);
    }
};

// ── Engine ──────────────────────────────────────────────────────────

pub const LayoutEngine = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    /// `null` (the default): every text measurement below goes through the
    /// exact same `measureTextBlock`/`textWidth`/`scaleFor` calls this
    /// engine has always used — zero behavior change, byte-identical
    /// output, existing goldens unaffected. Set via `setTextStack` (see
    /// `viewer.zig`'s `Viewer.setTextStack`) to route measurement through a
    /// `PlatformStack` instead, once a viewer has opted into `.platform`
    /// text metrics.
    text_stack: ?*const TextStack = null,
    pictures: ?*const Pictures = null,
    /// Width ranges from `rules`, for the elements that have any.
    ranges: Ranges = .empty,
    height_ranges: Ranges = .empty,
    /// Elements that size rules can name besides those being laid out.
    others: ?*const constraints.Others = null,
    /// Problems with `rules` in the last layout. Valid until the next.
    issues: std.ArrayList(constraints.Issue) = .empty,
    /// Off only in the test which checks that this changes nothing.
    remember: bool = true,

    pub fn init(allocator: Allocator) LayoutEngine {
        return .{ .allocator = allocator, .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn setTextStack(self: *LayoutEngine, stack: ?*const TextStack) void {
        self.text_stack = stack;
    }

    pub fn deinit(self: *LayoutEngine) void {
        self.arena.deinit();
    }

    /// Lay out the tree into a viewport of width × height px. Writes
    /// `node.computed_layout` on every visited node.
    pub fn layout(self: *LayoutEngine, root: *RenderNode, width: f32, height: f32) !LayoutResult {
        return self.layoutAt(root, .{ .width = width, .height = height });
    }

    /// The size a layer would take by itself, at most `width` by `height`.
    pub fn sizeOf(self: *LayoutEngine, root: *RenderNode, width: f32, height: f32) ![2]f32 {
        var result = try self.prepare(root, .{ .width = width, .height = height });
        result.deinit(self.allocator);
        const size = try self.measure(root, width, height);
        return .{ @min(width, @ceil(size.w)), @min(height, @ceil(size.h)) };
    }

    /// Lay out an independent layer at a caller-selected origin.
    pub fn layoutAt(self: *LayoutEngine, root: *RenderNode, rect: ComputedLayout) !LayoutResult {
        var result = try self.prepare(root, rect);
        errdefer result.deinit(self.allocator);
        for ([_]Axis{ .width, .height }, [_]f32{ rect.width, rect.height }) |axis, size| {
            if (self.map(axis).get(root.id)) |range| {
                if (range.min > size + 0.01) try self.issues.append(self.arena.allocator(), axis.shortage(root.id, range.min - size));
            }
        }
        try self.arrange(root, rect.x, rect.y, rect.width, rect.height, &result);
        return result;
    }

    /// Solve the size rules for a layer.
    fn prepare(self: *LayoutEngine, root: *RenderNode, rect: ComputedLayout) !LayoutResult {
        _ = self.arena.reset(.retain_capacity);
        self.ranges = .empty;
        self.height_ranges = .empty;
        self.issues = .empty;
        // Validate both graphs before consulting the text stack. Width
        // depends only on width. Heights may read line breaks at that
        // width, but no edge runs from height back to width.
        forget(root);
        const a = self.arena.allocator();
        const widths = try constraints.Plan.buildAxis(a, root, .width, self.others);
        const heights = try constraints.Plan.buildAxis(a, root, .height, self.others);
        if (widths) |plan| {
            try self.solve(&plan);
            forget(root);
        }
        var result = LayoutResult{
            .rects = std.AutoHashMap(u32, ComputedLayout).init(self.allocator),
            .parents = std.AutoHashMap(u32, *RenderNode).init(self.allocator),
            .paint_order = .empty,
        };
        errdefer result.deinit(self.allocator);
        if (heights) |plan| {
            // Reuse the normal flex algorithm to get exact assigned widths
            // (including padding, percentage widths, gaps and rounding).
            // Keep only the final pass's space diagnostics and paint order.
            const n = self.issues.items.len;
            try self.arrange(root, rect.x, rect.y, rect.width, rect.height, &result);
            self.issues.shrinkRetainingCapacity(n);
            result.paint_order.clearRetainingCapacity();
            try self.solve(&plan);
            forget(root);
        }
        return result;
    }

    /// The least width, in whole units up to `limit`, at which every size rule
    /// holds. Null if none does. Meant for tests and design tools.
    pub fn leastWidth(self: *LayoutEngine, root: *RenderNode, height: f32, limit: u32) !?f32 {
        return self.least(root, .width, height, limit);
    }

    pub fn leastHeight(self: *LayoutEngine, root: *RenderNode, width: f32, limit: u32) !?f32 {
        return self.least(root, .height, width, limit);
    }

    fn least(self: *LayoutEngine, root: *RenderNode, axis: Axis, other: f32, limit: u32) !?f32 {
        var low: u64 = 0;
        var high = @as(u64, limit) + 1;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const size: f32 = @floatFromInt(mid);
            var result = try self.layout(root, if (axis == .width) size else other, if (axis == .height) size else other);
            result.deinit(self.allocator);
            if (self.issues.items.len == 0) high = mid else low = mid + 1;
        }
        return if (low > limit) null else @floatFromInt(low);
    }

    fn map(self: *const LayoutEngine, axis: Axis) *const Ranges {
        return if (axis == .width) &self.ranges else &self.height_ranges;
    }

    /// Compute each natural and final size once in dependency order.
    fn solve(self: *LayoutEngine, plan: *const constraints.Plan) Allocator.Error!void {
        const arena = self.arena.allocator();
        const axis = plan.axis;
        const ranges = if (axis == .width) &self.ranges else &self.height_ranges;
        try self.issues.appendSlice(arena, plan.issues);
        const values = try arena.alloc(f32, plan.order.len);
        for (plan.order) |cell| {
            const n = cell / 2;
            const node = plan.nodes[n];
            if (cell % 2 == 0) {
                values[cell] = try self.naturalSize(node, plan, values);
                continue;
            }
            const natural = values[cell - 1];
            if (!axis.any(node)) {
                values[cell] = natural;
                continue;
            }
            var range: constraints.Range = .{ .min = axis.min(node) orelse 0 };
            if (axis.max(node)) |m| range.max = @max(range.min, m);
            for (constraints.allRules(node), 0..) |rule, r| {
                if (!axis.has(rule)) continue;
                if (plan.isDropped(n, r)) continue;
                const source = if (constraints.sourceCell(&plan.index, rule.source)) |from| values[from] else constraints.known(self.others, rule.source).?;
                const target = source * rule.scale + rule.add;
                if (!std.math.isFinite(target)) {
                    try self.issues.append(arena, .{ .axis = axis, .kind = .invalid_rule, .node = node.id, .rule = r });
                    continue;
                }
                const apart = constraints.narrow(&range, rule.bound, target);
                if (apart > 0) try self.issues.append(arena, .{ .axis = axis, .kind = .contradiction, .node = node.id, .rule = r, .amount = apart });
            }
            try ranges.put(arena, node.id, range);
            values[cell] = @min(@max(natural, range.min), range.max);
        }
    }

    fn naturalSize(self: *LayoutEngine, node: *const RenderNode, plan: *const constraints.Plan, values: []const f32) Allocator.Error!f32 {
        const axis = plan.axis;
        const p = node.look;
        if (axis.fixed(node)) |v| return clampAxis(v, axis.min(node), axis.max(node));
        const value = switch (node.node_type) {
            .separator => if (axis == .width) @as(f32, 0) else SEPARATOR_HEIGHT,
            .box, .scroll => size: {
                const ins = insetsOf(node);
                const kids = node.children.items;
                const row = node.node_type != .scroll and isRow(node);
                if (drawn(node)) |s| break :size if (axis == .width) s[0] + ins.left + ins.right else s[1] + ins.top + ins.bottom;
                if (axis == .height and wraps(node)) {
                    // The widths are settled, so the lines are too: x starts over on each.
                    var height = ins.top + ins.bottom;
                    var line: f32 = 0;
                    var last: f32 = -std.math.inf(f32);
                    for (kids) |child| {
                        const x = if (child.computed_layout) |c| c.x else 0;
                        if (x <= last) {
                            height += line + (p.gap orelse 0);
                            line = 0;
                        }
                        last = x;
                        line = @max(line, values[plan.index.get(child.id).? * 2 + 1]);
                    }
                    break :size height + line;
                }
                const sum = row == (axis == .width);
                var total: f32 = if (sum and kids.len > 1) (p.gap orelse 0) * @as(f32, @floatFromInt(kids.len - 1)) else 0;
                for (kids) |child| {
                    const v = values[plan.index.get(child.id).? * 2 + 1];
                    total = if (sum) total + v else @max(total, v);
                }
                break :size total + if (axis == .width) ins.left + ins.right else ins.top + ins.bottom;
            },
            else => size: {
                // Percentages are resolved during allocation. Applying a
                // percentage to an already assigned width would do it twice.
                var leaf = node.*;
                var look = node.look.*;
                look.width = null;
                look.height = null;
                leaf.look = &look;
                leaf.measured = @splat(.{});
                const width = if (axis == .width) 1e9 else if (node.computed_layout) |r| r.width else 0;
                const m = try self.measure(&leaf, width, 1e9);
                break :size if (axis == .width) m.w else m.h;
            },
        };
        return clampAxis(value, axis.min(node), axis.max(node));
    }

    fn minimum(self: *const LayoutEngine, node: *const RenderNode, axis: Axis) ?f32 {
        return if (self.map(axis).get(node.id)) |r| r.min else axis.min(node);
    }

    fn maximum(self: *const LayoutEngine, node: *const RenderNode, axis: Axis) ?f32 {
        return if (self.map(axis).get(node.id)) |r| r.max else axis.max(node);
    }

    fn clamp(self: *const LayoutEngine, value: f32, node: *const RenderNode, axis: Axis) f32 {
        return clampAxis(value, self.minimum(node, axis), self.maximum(node, axis));
    }

    // ── Measure: intrinsic size within an available width ─────────────

    const Size = struct { w: f32, h: f32, steady: bool = false };

    /// Parents ask for the same size several times, and each level of nesting
    /// would multiply that, so remember the last few answers.
    pub fn measure(self: *LayoutEngine, node: *RenderNode, avail_w: f32, avail_h: f32) Allocator.Error!Size {
        if (self.remember) for (node.measured) |m| {
            const same = m.avail[0] == avail_w and m.avail[1] == avail_h;
            if (same or (m.steady and m.size[0] <= avail_w and avail_w <= m.avail[0])) return .{ .w = m.size[0], .h = m.size[1], .steady = m.steady };
        };
        const m = try self.measureNow(node, avail_w, avail_h);
        const old = node.measured;
        node.measured = .{ .{ .avail = .{ avail_w, avail_h }, .size = .{ m.w, m.h }, .steady = m.steady }, old[0], old[1], old[2] };
        return m;
    }

    fn forget(node: *RenderNode) void {
        node.measured = @splat(.{});
        for (node.children.items) |child| forget(child);
    }

    fn measureNow(self: *LayoutEngine, node: *const RenderNode, avail_w: f32, avail_h: f32) Allocator.Error!Size {
        const ew = explicitSize(node.look.width, avail_w);
        const eh = explicitSize(node.look.height, avail_h);
        // Percentages depend on the space offered. So do separators, shares
        // of free space, and text that shrinks to fit.
        const p = node.look;
        var steady = (p.width == null or p.width.? == .number) and (p.height == null or p.height.? == .number);
        if (ew != null and eh != null) return .{ .w = self.clamp(ew.?, node, .width), .h = self.clamp(eh.?, node, .height), .steady = steady };

        var w: f32 = 0;
        var h: f32 = 0;

        switch (node.node_type) {
            .text => {
                const allowed = @min(avail_w, self.clamp(ew orelse avail_w, node, .width));
                const block = try Paragraph.build(self.arena.allocator(), self.text_stack, node, allowed);
                w = block.width;
                h = block.height;
                if (p.text_overflow == .shrink) steady = false;
            },
            .separator => {
                w = avail_w;
                h = SEPARATOR_HEIGHT;
                steady = false;
            },
            .input => {
                const ins = inputInsets(node);
                const lines: f32 = if (node.flags().multiline) 3 else 1;
                const label = text_runs.shownValue(node) orelse (node.props.placeholder orelse "");
                if (self.text_stack) |stack| {
                    const m = stack.measureLine(label, baseOptions(stack, node));
                    w = @max(@ceil(m.width) + ins.left + ins.right, 80);
                    h = lines * m.line_height + ins.top + ins.bottom;
                } else {
                    const scale = scaleFor(node.look.size);
                    w = @max(textWidth(label, scale) + ins.left + ins.right, 80);
                    h = lines * LINE_HEIGHT * scale + ins.top + ins.bottom;
                }
            },
            .image, .canvas => {
                w = 80;
                h = 40;
                // One unit for each pixel, unless there is less room or one
                // side is given. The other follows it.
                if (if (self.pictures) |all| all.find(node.props.picture) else null) |picture| {
                    const shape = @as(f32, @floatFromInt(picture.height)) / @as(f32, @floatFromInt(picture.width));
                    if (eh) |given| {
                        w = given / shape;
                    } else {
                        w = ew orelse @min(@as(f32, @floatFromInt(picture.width)), self.clamp(avail_w, node, .width));
                        h = w * shape;
                        steady = false;
                    }
                }
            },
            .scroll, .box => {
                const ins = insetsOf(node);
                // A maximum width can wrap what is inside, and make it higher.
                const inner_w = self.clamp(ew orelse avail_w, node, .width) - ins.left - ins.right;
                const inner_h = (eh orelse avail_h) - ins.top - ins.bottom;
                const gap = node.look.gap orelse 0;
                const row = isRow(node);
                const n = node.children.items.len;
                const gaps = gap * @as(f32, @floatFromInt(if (n > 0) n - 1 else 0));
                var main_sum: f32 = 0;
                var cross_max: f32 = 0;
                if (wraps(node)) {
                    const lines = try self.breakLines(node, inner_w, inner_h);
                    for (lines) |line| {
                        main_sum = @max(main_sum, line.width);
                        cross_max += line.height;
                    }
                    cross_max += gap * @as(f32, @floatFromInt(lines.len -| 1));
                    main_sum -= gaps;
                    steady = false;
                } else if (row) {
                    for (node.children.items) |child| {
                        const m = try self.measure(child, inner_w, inner_h);
                        main_sum += m.w;
                        if (!m.steady or (child.look.flex orelse 0) > 0) steady = false;
                    }
                    const sizes = try self.mainSizes(node.children.items, inner_w - gaps, true, inner_h, null);
                    cross_max = try self.lineHeight(node, node.children.items, sizes, inner_h);
                } else {
                    for (node.children.items) |child| {
                        const m = try self.measure(child, inner_w, inner_h);
                        main_sum += m.h;
                        cross_max = @max(cross_max, m.w);
                        steady = steady and m.steady;
                    }
                }
                main_sum += gaps;
                w = (if (row) main_sum else cross_max) + ins.left + ins.right;
                h = (if (row) cross_max else main_sum) + ins.top + ins.bottom;
                if (drawn(node)) |s| {
                    w += s[0];
                    h += s[1];
                }
            },
        }

        if (ew) |v| w = v;
        if (eh) |v| h = v;
        const width = self.clamp(w, node, .width);
        return .{
            .w = width,
            .h = self.clamp(h, node, .height),
            // Contents cut off by a maximum could still change below it.
            .steady = steady and width >= w,
        };
    }

    // ── Arrange: assign a border-box rect, then place children ────────

    fn arrange(self: *LayoutEngine, node: *RenderNode, x: f32, y: f32, w: f32, h: f32, result: *LayoutResult) Allocator.Error!void {
        const rect = ComputedLayout{ .x = x, .y = y, .width = w, .height = h };
        node.computed_layout = rect;
        try result.rects.put(node.id, rect);
        try result.paint_order.append(self.allocator, node);

        if (node.node_type != .box and node.node_type != .scroll) return;
        if (node.children.items.len == 0) return;

        const ins = insetsOf(node);
        const cx = x + ins.left;
        const cy = y + ins.top;
        const cw = @max(0, w - ins.left - ins.right);
        const ch = @max(0, h - ins.top - ins.bottom);

        for (node.children.items) |child| try result.parents.put(child.id, node);

        if (node.node_type == .scroll) {
            try self.arrangeScroll(node, cx, cy, cw, ch, result);
            return;
        }

        if (wraps(node)) {
            var top = cy;
            for (try self.breakLines(node, cw, ch)) |line| {
                try self.arrangeLine(node, node.children.items[line.start..line.end], cx, top, cw, line.height, result);
                top += line.height + (node.look.gap orelse 0);
            }
        } else try self.arrangeLine(node, node.children.items, cx, cy, cw, ch, result);
    }

    const RowLine = struct { start: usize, end: usize, width: f32, height: f32 };

    /// Which children of a wrapping row share a line, like words. One that
    /// grows asks for its content's width here, and takes a share of what its
    /// line has left later.
    fn breakLines(self: *LayoutEngine, node: *const RenderNode, main: f32, cross: f32) Allocator.Error![]const RowLine {
        const arena = self.arena.allocator();
        const kids = node.children.items;
        const gap = node.look.gap orelse 0;
        var lines: std.ArrayList(RowLine) = .empty;
        var line: RowLine = .{ .start = 0, .end = 0, .width = 0, .height = 0 };
        for (kids, 0..) |child, i| {
            const w = self.clamp(explicitSize(child.look.width, main) orelse (try self.measure(child, main, cross)).w, child, .width);
            const next = line.width + w + if (line.end > line.start) gap else 0;
            // Sizes are rounded when placed, so ignore less than that.
            if (line.end > line.start and next > main + 0.01) {
                try lines.append(arena, line);
                line = .{ .start = i, .end = i + 1, .width = w, .height = 0 };
            } else {
                line.end = i + 1;
                line.width = next;
            }
        }
        if (line.end > line.start) try lines.append(arena, line);
        for (lines.items) |*l| {
            const part = kids[l.start..l.end];
            const sizes = try self.mainSizes(part, main - gap * @as(f32, @floatFromInt(part.len - 1)), true, cross, null);
            l.height = try self.lineHeight(node, part, sizes, cross);
        }
        return lines.items;
    }

    fn lineHeight(self: *LayoutEngine, node: *const RenderNode, kids: []*RenderNode, widths: []const f32, avail: f32) Allocator.Error!f32 {
        const baseline = node.look.@"align" == .baseline;
        var above: f32 = 0;
        var below: f32 = 0;
        for (kids, widths) |child, w| {
            const h = (try self.measure(child, w, avail)).h;
            const at = if (baseline) try self.ascent(child, w, h) else 0;
            above = @max(above, at);
            below = @max(below, h - at);
        }
        return above + below;
    }

    /// From the top of an element of this size to the baseline of its first
    /// line of text, or to its bottom if it has none.
    fn ascent(self: *LayoutEngine, node: *RenderNode, w: f32, h: f32) Allocator.Error!f32 {
        const opts = baseOptions(self.text_stack, node);
        const metrics: ?text_stack_mod.LineMetrics = if (self.text_stack) |stack| stack.measureLine("", opts) else null;
        const text = if (metrics) |m| m.baseline orelse m.line_height else (font.ASCENT_PAD + @as(f32, @floatFromInt(font.GLYPH_H))) * scaleFor(opts.size);
        switch (node.node_type) {
            .text => return text,
            .input => {
                const m = metrics orelse return inputTextTop(node) + text;
                return text + if (node.flags().multiline) inputTextTop(node) else @round((h - m.line_height) / 2);
            },
            .box, .scroll => {
                const kids = node.children.items;
                if (kids.len == 0) return h;
                const ins = insetsOf(node);
                const inner_w = @max(0, w - ins.left - ins.right);
                const inner_h = @max(0, h - ins.top - ins.bottom);
                const look = node.look;
                if (isRow(node) and look.@"align" == .baseline) {
                    var most: f32 = 0;
                    for (kids) |child| {
                        const m = try self.measure(child, inner_w, inner_h);
                        most = @max(most, try self.ascent(child, m.w, m.h));
                    }
                    return ins.top + most;
                }
                const m = try self.measure(kids[0], inner_w, inner_h);
                var left = inner_h - m.h;
                var place: types.Align = if (isRow(node)) look.@"align" orelse .stretch else switch (look.justify orelse .start) {
                    .center => .center,
                    .end => .end,
                    else => .start,
                };
                if (!isRow(node)) {
                    for (kids[1..]) |child| left -= (try self.measure(child, inner_w, inner_h)).h + (look.gap orelse 0);
                    if (node.node_type == .scroll or left < 0) place = .start;
                }
                const stretched = place == .stretch and explicitSize(kids[0].look.height, inner_h) == null;
                const offset = switch (place) {
                    .center => left / 2,
                    .end => left,
                    else => 0,
                };
                return ins.top + offset + try self.ascent(kids[0], m.w, if (stretched) inner_h else m.h);
            },
            else => return h,
        }
    }

    /// Place children side by side, or below each other in a column.
    fn arrangeLine(self: *LayoutEngine, node: *RenderNode, kids: []*RenderNode, cx: f32, cy: f32, cw: f32, ch: f32, result: *LayoutResult) Allocator.Error!void {
        const row = isRow(node);
        const gap = node.look.gap orelse 0;
        const main = if (row) cw else ch;

        const gaps = gap * @as(f32, @floatFromInt(if (kids.len > 0) kids.len - 1 else 0));
        const sizes = try self.mainSizes(kids, main - gaps, row, if (row) ch else cw, node.id);

        var cursor: f32 = if (row) cx else cy;
        var between = gap;
        var sizes_sum: f32 = 0;
        for (sizes) |s| sizes_sum += s;
        const leftover = main - gaps - sizes_sum;
        if (leftover > 0) {
            switch (node.look.justify orelse .start) {
                .center => cursor += leftover / 2,
                .end => cursor += leftover,
                .between => if (kids.len > 1) {
                    between = gap + leftover / @as(f32, @floatFromInt(kids.len - 1));
                },
                .around => {
                    between = gap + leftover / @as(f32, @floatFromInt(kids.len));
                    cursor += (between - gap) / 2;
                },
                .evenly => {
                    between = gap + leftover / @as(f32, @floatFromInt(kids.len + 1));
                    cursor += between - gap;
                },
                .start => {},
            }
        }

        const alignv = node.look.@"align" orelse .stretch;
        // Only in a row do children have lines of text side by side.
        const by_text = row and alignv == .baseline;
        var baseline: f32 = 0;
        if (by_text) for (kids, sizes) |child, w| {
            const h = @min(ch, (try self.measure(child, @round(w), ch)).h);
            baseline = @max(baseline, try self.ascent(child, @round(w), h));
        };
        for (kids, 0..) |child, i| {
            const main_size = @round(sizes[i]);
            const cross_avail: f32 = if (row) ch else cw;

            var cross_size: f32 = undefined;
            const explicit_cross = explicitSize(if (row) child.look.height else child.look.width, cross_avail);
            if (explicit_cross) |v| {
                cross_size = v;
            } else if (alignv == .stretch) {
                cross_size = cross_avail;
            } else {
                const m = try self.measure(child, if (row) main_size else cross_avail, if (row) cross_avail else main_size);
                cross_size = if (row) m.h else m.w;
            }
            const cross: Axis = if (row) .height else .width;
            cross_size = self.clamp(cross_size, child, cross);
            if (self.map(cross).contains(child.id) and cross_size > cross_avail + 0.01) {
                try self.issues.append(self.arena.allocator(), cross.shortage(child.id, cross_size - cross_avail));
            }
            cross_size = @min(cross_size, cross_avail);

            var cross_offset: f32 = 0;
            if (alignv == .center) cross_offset = (cross_avail - cross_size) / 2;
            if (alignv == .end) cross_offset = cross_avail - cross_size;
            if (by_text) cross_offset = baseline - try self.ascent(child, main_size, cross_size);

            if (row) {
                try self.arrange(child, @round(cursor), @round(cy + cross_offset), main_size, @round(cross_size), result);
            } else {
                try self.arrange(child, @round(cx + cross_offset), @round(cursor), @round(cross_size), main_size, result);
            }
            cursor += sizes[i] + (if (i < kids.len - 1) between else 0);
        }
    }

    /// Keep rule floors when flex allocation or compression would violate
    /// them. Redistribute space left by a flex item reaching its ceiling.
    /// At least one more size freezes per pass, so this always terminates.
    fn holdRanges(self: *LayoutEngine, kids: []*RenderNode, sizes: []f32, main: f32, axis: Axis, report: ?u32) Allocator.Error!void {
        const ranges = self.map(axis);
        if (ranges.count() == 0) return;
        var required: f32 = 0;
        var any = false;
        for (kids, sizes) |k, *v| {
            if (ranges.get(k.id)) |r| {
                any = true;
                required += r.min;
                v.* = std.math.clamp(v.*, r.min, r.max);
            }
        }
        if (!any) return;
        if (required > main) {
            for (kids, sizes) |k, *v| v.* = if (ranges.get(k.id)) |r| r.min else 0;
            if (report) |id| {
                if (required > main + 0.01) try self.issues.append(self.arena.allocator(), axis.shortage(id, required - main));
            }
            return;
        }
        for (0..kids.len + 1) |_| {
            var used: f32 = 0;
            var shrink: f32 = 0;
            var grow: f32 = 0;
            for (kids, sizes) |k, v| {
                const r = ranges.get(k.id) orelse constraints.Range{};
                used += v;
                if (v > r.min) shrink += v;
                if (v < (self.maximum(k, axis) orelse std.math.inf(f32))) grow += @max(0, k.look.flex orelse 0);
            }
            const delta = main - used;
            if (@abs(delta) < 0.001 or (delta < 0 and shrink <= 0) or (delta > 0 and grow <= 0)) return;
            for (kids, sizes) |k, *v| {
                if (delta < 0) {
                    const r = ranges.get(k.id) orelse constraints.Range{};
                    if (v.* > r.min) v.* = @max(r.min, v.* + delta * v.* / shrink);
                } else {
                    const upper = self.maximum(k, axis) orelse std.math.inf(f32);
                    if (v.* < upper) v.* = @min(upper, v.* + delta * @max(0, k.look.flex orelse 0) / grow);
                }
            }
        }
    }

    /// Main-axis sizes for a box's children within `main` px: explicit
    /// size, else flex-basis-0 for flex children, else intrinsic.
    /// Positive free space distributes to flex children by weight;
    /// negative free space shrinks compressible children proportionally
    /// (the min-content floor: text never compresses in the column axis,
    /// only box/scroll do). Returns a slice owned by the engine's arena.
    fn mainSizes(self: *LayoutEngine, kids: []*RenderNode, main: f32, row: bool, cross_avail: f32, report: ?u32) Allocator.Error![]f32 {
        const axis: Axis = if (row) .width else .height;
        const arena = self.arena.allocator();
        const basis = try arena.alloc(f32, kids.len);
        for (kids, 0..) |child, i| {
            const explicit = explicitSize(if (row) child.look.width else child.look.height, main);
            if (explicit) |v| {
                basis[i] = self.clamp(v, child, axis);
                continue;
            }
            if ((child.look.flex orelse 0) > 0) {
                basis[i] = 0;
                continue;
            }
            const m = try self.measure(child, if (row) main else cross_avail, if (row) cross_avail else main);
            basis[i] = if (row) m.w else m.h;
        }

        const sizes = try arena.dupe(f32, basis);
        var basis_sum: f32 = 0;
        for (basis) |b| basis_sum += b;
        const free = main - basis_sum;
        var flex_total: f32 = 0;
        for (kids) |k| flex_total += k.look.flex orelse 0;

        if (free > 0 and flex_total > 0) {
            for (kids, 0..) |k, i| {
                const f = k.look.flex orelse 0;
                if (f > 0) {
                    sizes[i] += free * f / flex_total;
                    sizes[i] = self.clamp(sizes[i], k, axis);
                }
            }
        } else if (free < 0) {
            // Areas that scroll give way before anything else, the last one first.
            var over = -free;
            var last = if (row) 0 else kids.len;
            while (last > 0) {
                last -= 1;
                if (kids[last].node_type != .scroll) continue;
                const less = @min(over, sizes[last]);
                sizes[last] -= less;
                over -= less;
            }
            if (over <= 0) {
                try self.holdRanges(kids, sizes, main, axis, report);
                return sizes;
            }
            var comp_total: f32 = 0;
            const compressible = try arena.alloc(bool, kids.len);
            for (kids, 0..) |k, i| {
                compressible[i] = row or k.node_type == .box;
                if (compressible[i]) comp_total += basis[i];
            }
            if (comp_total > 0) {
                const scale = @max(0, (comp_total - over) / comp_total);
                for (0..sizes.len) |i| {
                    if (compressible[i]) sizes[i] = basis[i] * scale;
                }
            }
        }
        try self.holdRanges(kids, sizes, main, axis, report);
        return sizes;
    }

    /// Scroll: children stack vertically at their intrinsic heights,
    /// offset by scrollTop; the renderer clips to the scroll rect.
    fn arrangeScroll(self: *LayoutEngine, node: *RenderNode, cx: f32, cy: f32, cw: f32, ch: f32, result: *LayoutResult) Allocator.Error!void {
        const gap = node.look.gap orelse 0;
        var y_cursor = cy - (node.props.scroll_top orelse 0);
        const x = @round(cx - (node.props.scroll_left orelse 0));
        // Children fill the content, which may be wider than what shows.
        const full = if (node.extra.extent) |e| @max(cw, e.width) else cw;
        for (node.children.items) |child| {
            var child_width = @max(full, explicitSize(child.look.width, cw) orelse 0);
            if (self.ranges.get(child.id)) |range| {
                if (range.min > full + 0.01) try self.issues.append(self.arena.allocator(), Axis.width.shortage(child.id, range.min - full));
                child_width = @min(child_width, range.max);
            } else child_width = @max(child_width, child.look.min_width orelse 0);
            const m = try self.measure(child, child_width, ch);
            try self.arrange(child, x, @round(y_cursor), child_width, @round(m.h), result);
            y_cursor += m.h + gap;
        }
    }
};

// ── Hit testing ─────────────────────────────────────────────────────

fn contains(rect: ComputedLayout, x: f32, y: f32) bool {
    return x >= rect.x and x < rect.x + rect.width and y >= rect.y and y < rect.y + rect.height;
}

/// Deepest (topmost-painted) node containing the point.
pub fn hitTest(result: *const LayoutResult, x: f32, y: f32) ?*RenderNode {
    var best: ?*RenderNode = null;
    for (result.paint_order.items) |node| {
        if (result.rects.get(node.id)) |rect| {
            if (contains(rect, x, y)) best = node;
        }
    }
    return best;
}

/// The input-routing target at a point: the nearest ancestor (inclusive)
/// of the hit node with the requested interactive behavior.
pub fn interactiveTargetAt(result: *const LayoutResult, x: f32, y: f32, behavior: types.Interactive) ?*RenderNode {
    var node = hitTest(result, x, y);
    while (node) |n| {
        if (n.props.interactive) |b| {
            if (b == behavior) return n;
        }
        node = result.parents.get(n.id);
    }
    return null;
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;

fn makeNode(allocator: Allocator, id: u32, node_type: NodeType, props: types.NodeProps) !*RenderNode {
    const node = try allocator.create(RenderNode);
    node.* = try RenderNode.init(allocator, id, node_type, props);
    return node;
}

test "wrapText breaks long lines at the column budget" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const lines = try wrapText(arena.allocator(), "hello world foo bar", 6 * 10, null); // 10 cols
    try testing.expect(lines.len >= 2);
    for (lines) |l| try testing.expect(charLen(l) <= 10);
}

test "wrapText hard-breaks a single overlong word" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const lines = try wrapText(arena.allocator(), "supercalifragilisticexpialidocious", 6 * 5, null); // 5 cols
    try testing.expect(lines.len > 1);
    try testing.expectEqual(@as(usize, 5), lines[0].len);
}

test "explicit newline always breaks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const lines = try wrapText(arena.allocator(), "a\nb", 1000, null);
    try testing.expectEqual(@as(usize, 2), lines.len);
}

test "leaf text node measures via wrapped width/height" {
    const a = testing.allocator;
    var engine = LayoutEngine.init(a);
    defer engine.deinit();
    var node = try makeNode(a, 1, .text, .{ .content = "hi" });
    defer {
        node.deinit();
        a.destroy(node);
    }
    const m = try engine.measure(node, 1000, 1000);
    try testing.expectEqual(@as(f32, 2 * ADVANCE), m.w);
    try testing.expectEqual(@as(f32, LINE_HEIGHT), m.h);
}

test "flex grow distributes positive free space by weight" {
    const a = testing.allocator;
    var engine = LayoutEngine.init(a);
    defer engine.deinit();

    var root = try makeNode(a, 1, .box, .{ .direction = .row });
    defer {
        root.deinit();
        a.destroy(root);
    }
    const childA = try makeNode(a, 2, .box, .{ .flex = 1 });
    const childB = try makeNode(a, 3, .box, .{ .flex = 3 });
    try root.addChild(childA);
    try root.addChild(childB);

    var result = try engine.layout(root, 400, 100);
    defer result.deinit(a);

    const rectA = result.rects.get(2).?;
    const rectB = result.rects.get(3).?;
    try testing.expectApproxEqAbs(@as(f32, 100), rectA.width, 1);
    try testing.expectApproxEqAbs(@as(f32, 300), rectB.width, 1);
}

test "explicit width takes precedence over flex basis" {
    const a = testing.allocator;
    var engine = LayoutEngine.init(a);
    defer engine.deinit();

    var root = try makeNode(a, 1, .box, .{ .direction = .row });
    defer {
        root.deinit();
        a.destroy(root);
    }
    const childA = try makeNode(a, 2, .box, .{ .width = .{ .number = 50 } });
    const childB = try makeNode(a, 3, .box, .{ .flex = 1 });
    try root.addChild(childA);
    try root.addChild(childB);

    var result = try engine.layout(root, 200, 100);
    defer result.deinit(a);

    try testing.expectApproxEqAbs(@as(f32, 50), result.rects.get(2).?.width, 1);
    try testing.expectApproxEqAbs(@as(f32, 150), result.rects.get(3).?.width, 1);
}

test "min-content floor: text height never compresses in the column axis" {
    const a = testing.allocator;
    var engine = LayoutEngine.init(a);
    defer engine.deinit();

    // Column direction, two children: a text block and a box; container
    // too short to fit both at their intrinsic heights — the box (a
    // compressible type) should give way, not the text.
    var root = try makeNode(a, 1, .box, .{ .direction = .column });
    defer {
        root.deinit();
        a.destroy(root);
    }
    const text_child = try makeNode(a, 2, .text, .{ .content = "hello" });
    const box_child = try makeNode(a, 3, .box, .{ .height = .{ .number = 200 } });
    try root.addChild(text_child);
    try root.addChild(box_child);

    var result = try engine.layout(root, 200, 50);
    defer result.deinit(a);

    const text_rect = result.rects.get(2).?;
    try testing.expectApproxEqAbs(@as(f32, LINE_HEIGHT), text_rect.height, 1);
}

test "nested row/column produces expected absolute rects" {
    const a = testing.allocator;
    var engine = LayoutEngine.init(a);
    defer engine.deinit();

    var root = try makeNode(a, 1, .box, .{ .direction = .column });
    defer {
        root.deinit();
        a.destroy(root);
    }
    const row = try makeNode(a, 2, .box, .{ .direction = .row, .height = .{ .number = 40 } });
    const leaf1 = try makeNode(a, 3, .box, .{ .width = .{ .number = 30 } });
    const leaf2 = try makeNode(a, 4, .box, .{ .width = .{ .number = 30 } });
    try row.addChild(leaf1);
    try row.addChild(leaf2);
    try root.addChild(row);

    var result = try engine.layout(root, 200, 200);
    defer result.deinit(a);

    const row_rect = result.rects.get(2).?;
    try testing.expectApproxEqAbs(@as(f32, 0), row_rect.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0), row_rect.y, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 200), row_rect.width, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 40), row_rect.height, 0.01);

    const leaf2_rect = result.rects.get(4).?;
    try testing.expectApproxEqAbs(@as(f32, 30), leaf2_rect.x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 0), leaf2_rect.y, 0.01);
}

test "hitTest finds the deepest node containing the point" {
    const a = testing.allocator;
    var engine = LayoutEngine.init(a);
    defer engine.deinit();

    var root = try makeNode(a, 1, .box, .{ .direction = .row });
    defer {
        root.deinit();
        a.destroy(root);
    }
    const child = try makeNode(a, 2, .box, .{ .width = .{ .number = 50 } });
    try root.addChild(child);

    var result = try engine.layout(root, 200, 100);
    defer result.deinit(a);

    const hit = hitTest(&result, 10, 10);
    try testing.expectEqual(@as(u32, 2), hit.?.id);

    const miss = hitTest(&result, 150, 10);
    try testing.expectEqual(@as(u32, 1), miss.?.id);
}

test "interactiveTargetAt walks up to the nearest clickable ancestor" {
    const a = testing.allocator;
    var engine = LayoutEngine.init(a);
    defer engine.deinit();

    var root = try makeNode(a, 1, .box, .{ .direction = .row, .interactive = .clickable });
    defer {
        root.deinit();
        a.destroy(root);
    }
    const child = try makeNode(a, 2, .box, .{ .width = .{ .number = 50 } });
    try root.addChild(child);

    var result = try engine.layout(root, 200, 100);
    defer result.deinit(a);

    const target = interactiveTargetAt(&result, 10, 10, .clickable);
    try testing.expectEqual(@as(u32, 1), target.?.id);
}

test "justify: center places leftover space symmetrically" {
    const a = testing.allocator;
    var engine = LayoutEngine.init(a);
    defer engine.deinit();

    var root = try makeNode(a, 1, .box, .{ .direction = .row, .justify = .center });
    defer {
        root.deinit();
        a.destroy(root);
    }
    const child = try makeNode(a, 2, .box, .{ .width = .{ .number = 40 } });
    try root.addChild(child);

    var result = try engine.layout(root, 200, 100);
    defer result.deinit(a);

    const rect = result.rects.get(2).?;
    try testing.expectApproxEqAbs(@as(f32, 80), rect.x, 1);
}

test "a box with a maximum width is as high as what wraps inside it" {
    const a = testing.allocator;
    var engine = LayoutEngine.init(a);
    defer engine.deinit();
    const make = struct {
        fn node(id: u32, props: types.NodeProps) !*RenderNode {
            const n = try a.create(RenderNode);
            n.* = try RenderNode.init(a, id, .box, props);
            return n;
        }
    }.node;
    const root = try make(1, .{ .direction = .column });
    defer {
        root.deinit();
        a.destroy(root);
    }
    const card = try make(2, .{ .direction = .row, .wrap = true, .max_width = 100 });
    for (3..6) |id| try card.addChild(try make(@intCast(id), .{ .width = .{ .number = 60 }, .height = .{ .number = 20 } }));
    try root.addChild(card);
    var result = try engine.layout(root, 400, 300);
    defer result.deinit(a);
    try testing.expectEqual(60, card.computed_layout.?.height);
}
