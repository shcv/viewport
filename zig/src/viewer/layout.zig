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
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const text_runs = @import("../core/text_runs.zig");
const text_stack_mod = @import("text_stack.zig");
const TextStack = text_stack_mod.TextStack;

const RenderNode = types.RenderNode;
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
    const cols: usize = if (cols_f < 1) 1 else @intFromFloat(cols_f);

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
                while (charLen(rest) > cols) {
                    const cut = @min(cols, rest.len);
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

/// `measureTextBlock`, but measuring each wrapped line's width through a
/// `TextStack` instead of the hardcoded `textWidth`/monospace-advance
/// formula — the platform-metrics path referenced by
/// `specs/design-decisions.md`'s hybrid canonical/platform decision: when a
/// viewer opts into `.platform` text metrics, layout geometry itself may
/// differ from the canonical bitmap font's (that's why ENV declares which
/// stack is active, so apps/proxies know their own canonical measurement
/// may not match). Wrapping (line breaks) still runs through the
/// canonical `wrapText` in both modes — reflow-only's contract is about
/// exact pixel geometry, not about which characters land on which line,
/// and greedy word-wrap over the monospace-equivalent column count is a
/// reasonable approximation either way (a full re-wrap using per-line
/// platform advances is deferred, see zig/CLAUDE.md's text-stack section).
pub fn measureTextBlockWithStack(allocator: Allocator, stack: *const TextStack, content: []const u8, max_width: f32, size: ?f32) !TextBlock {
    const lines = try wrapText(allocator, content, max_width, size);
    var width: f32 = 0;
    var line_height: f32 = LINE_HEIGHT * scaleFor(size);
    for (lines) |l| {
        const m = stack.measureLine(l, .{ .size = size });
        width = @max(width, m.width);
        line_height = m.line_height;
    }
    return .{ .width = width, .height = @as(f32, @floatFromInt(lines.len)) * line_height, .lines = lines };
}

// ── Prop helpers ────────────────────────────────────────────────────

const Insets = struct { top: f32, right: f32, bottom: f32, left: f32 };

fn insetsOf(node: *const RenderNode) Insets {
    var pad = Insets{ .top = 0, .right = 0, .bottom = 0, .left = 0 };
    if (node.props.padding) |p| {
        switch (p) {
            .uniform => |v| pad = .{ .top = v, .right = v, .bottom = v, .left = v },
            .axis => |a| pad = .{ .top = a[0], .right = a[1], .bottom = a[0], .left = a[1] },
            .sides => |s| pad = .{ .top = s[0], .right = s[1], .bottom = s[2], .left = s[3] },
        }
    }
    const bw: f32 = if (node.props.border) |b| @max(1, @round(b.width orelse 1)) else 0;
    return .{ .top = pad.top + bw, .right = pad.right + bw, .bottom = pad.bottom + bw, .left = pad.left + bw };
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

fn isRow(node: *const RenderNode) bool {
    return (node.props.direction orelse .column) == .row;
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
        _ = self.arena.reset(.retain_capacity);
        var result = LayoutResult{
            .rects = std.AutoHashMap(u32, ComputedLayout).init(self.allocator),
            .parents = std.AutoHashMap(u32, *RenderNode).init(self.allocator),
            .paint_order = .empty,
        };
        try self.arrange(root, 0, 0, width, height, &result);
        return result;
    }

    // ── Measure: intrinsic size within an available width ─────────────

    pub fn measure(self: *LayoutEngine, node: *const RenderNode, avail_w: f32, avail_h: f32) Allocator.Error!struct { w: f32, h: f32 } {
        const ew = explicitSize(node.props.width, avail_w);
        const eh = explicitSize(node.props.height, avail_h);
        if (ew != null and eh != null) return .{ .w = ew.?, .h = eh.? };

        var w: f32 = 0;
        var h: f32 = 0;

        switch (node.node_type) {
            .text => {
                const content = try text_runs.textOf(self.arena.allocator(), node.props);
                const block = if (self.text_stack) |stack|
                    try measureTextBlockWithStack(self.arena.allocator(), stack, content, ew orelse avail_w, node.props.size)
                else
                    try measureTextBlock(self.arena.allocator(), content, ew orelse avail_w, node.props.size);
                w = block.width;
                h = block.height;
            },
            .separator => {
                w = avail_w;
                h = SEPARATOR_HEIGHT;
            },
            .input => {
                const lines: f32 = if (node.props.multiline orelse false) 3 else 1;
                const label = node.props.value orelse (node.props.placeholder orelse "");
                if (self.text_stack) |stack| {
                    const m = stack.measureLine(label, .{ .size = node.props.size });
                    w = @max(m.width + 2 * (INPUT_PAD_X + INPUT_BORDER), 80);
                    h = lines * m.line_height + 2 * (INPUT_PAD_Y + INPUT_BORDER);
                } else {
                    const scale = scaleFor(node.props.size);
                    w = @max(textWidth(label, scale) + 2 * (INPUT_PAD_X + INPUT_BORDER), 80);
                    h = lines * LINE_HEIGHT * scale + 2 * (INPUT_PAD_Y + INPUT_BORDER);
                }
            },
            .image, .canvas => {
                w = 80;
                h = 40;
            },
            .scroll, .box => {
                const ins = insetsOf(node);
                const inner_w = (ew orelse avail_w) - ins.left - ins.right;
                const inner_h = (eh orelse avail_h) - ins.top - ins.bottom;
                const gap = node.props.gap orelse 0;
                const row = isRow(node);
                const n = node.children.items.len;
                const gaps = gap * @as(f32, @floatFromInt(if (n > 0) n - 1 else 0));
                var main_sum: f32 = 0;
                var cross_max: f32 = 0;
                if (row) {
                    for (node.children.items) |child| {
                        const m = try self.measure(child, inner_w, inner_h);
                        main_sum += m.w;
                    }
                    const sizes = try self.mainSizes(node.children.items, inner_w - gaps, true, inner_h);
                    for (node.children.items, 0..) |child, i| {
                        const m = try self.measure(child, sizes[i], inner_h);
                        cross_max = @max(cross_max, m.h);
                    }
                } else {
                    for (node.children.items) |child| {
                        const m = try self.measure(child, inner_w, inner_h);
                        main_sum += m.h;
                        cross_max = @max(cross_max, m.w);
                    }
                }
                main_sum += gaps;
                w = (if (row) main_sum else cross_max) + ins.left + ins.right;
                h = (if (row) cross_max else main_sum) + ins.top + ins.bottom;
            },
        }

        if (ew) |v| w = v;
        if (eh) |v| h = v;
        return .{
            .w = clampAxis(w, node.props.min_width, node.props.max_width),
            .h = clampAxis(h, node.props.min_height, node.props.max_height),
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

        const row = isRow(node);
        const gap = node.props.gap orelse 0;
        const main = if (row) cw else ch;
        const kids = node.children.items;

        const gaps = gap * @as(f32, @floatFromInt(if (kids.len > 0) kids.len - 1 else 0));
        const sizes = try self.mainSizes(kids, main - gaps, row, if (row) ch else cw);

        var cursor: f32 = if (row) cx else cy;
        var between = gap;
        var sizes_sum: f32 = 0;
        for (sizes) |s| sizes_sum += s;
        const leftover = main - gaps - sizes_sum;
        if (leftover > 0) {
            switch (node.props.justify orelse .start) {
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

        const alignv = node.props.@"align" orelse .stretch;
        for (kids, 0..) |child, i| {
            const main_size = @round(sizes[i]);
            const cross_avail: f32 = if (row) ch else cw;

            var cross_size: f32 = undefined;
            const explicit_cross = explicitSize(if (row) child.props.height else child.props.width, cross_avail);
            if (explicit_cross) |v| {
                cross_size = v;
            } else if (alignv == .stretch) {
                cross_size = cross_avail;
            } else {
                const m = try self.measure(child, if (row) main_size else cross_avail, if (row) cross_avail else main_size);
                cross_size = if (row) m.h else m.w;
            }
            cross_size = clampAxis(
                cross_size,
                if (row) child.props.min_height else child.props.min_width,
                if (row) child.props.max_height else child.props.max_width,
            );
            cross_size = @min(cross_size, cross_avail);

            var cross_offset: f32 = 0;
            if (alignv == .center) cross_offset = (cross_avail - cross_size) / 2;
            if (alignv == .end) cross_offset = cross_avail - cross_size;

            if (row) {
                try self.arrange(child, @round(cursor), @round(cy + cross_offset), main_size, @round(cross_size), result);
            } else {
                try self.arrange(child, @round(cx + cross_offset), @round(cursor), @round(cross_size), main_size, result);
            }
            cursor += sizes[i] + (if (i < kids.len - 1) between else 0);
        }
    }

    /// Main-axis sizes for a box's children within `main` px: explicit
    /// size, else flex-basis-0 for flex children, else intrinsic.
    /// Positive free space distributes to flex children by weight;
    /// negative free space shrinks compressible children proportionally
    /// (the min-content floor: text never compresses in the column axis,
    /// only box/scroll do). Returns a slice owned by the engine's arena.
    fn mainSizes(self: *LayoutEngine, kids: []*RenderNode, main: f32, row: bool, cross_avail: f32) Allocator.Error![]f32 {
        const arena = self.arena.allocator();
        const basis = try arena.alloc(f32, kids.len);
        for (kids, 0..) |child, i| {
            const explicit = explicitSize(if (row) child.props.width else child.props.height, main);
            if (explicit) |v| {
                basis[i] = clampAxis(v, if (row) child.props.min_width else child.props.min_height, if (row) child.props.max_width else child.props.max_height);
                continue;
            }
            if ((child.props.flex orelse 0) > 0) {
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
        for (kids) |k| flex_total += k.props.flex orelse 0;

        if (free > 0 and flex_total > 0) {
            for (kids, 0..) |k, i| {
                const f = k.props.flex orelse 0;
                if (f > 0) {
                    sizes[i] += free * f / flex_total;
                    sizes[i] = clampAxis(sizes[i], if (row) k.props.min_width else k.props.min_height, if (row) k.props.max_width else k.props.max_height);
                }
            }
        } else if (free < 0) {
            var comp_total: f32 = 0;
            const compressible = try arena.alloc(bool, kids.len);
            for (kids, 0..) |k, i| {
                compressible[i] = row or k.node_type == .box or k.node_type == .scroll;
                if (compressible[i]) comp_total += basis[i];
            }
            if (comp_total > 0) {
                const scale = @max(0, (comp_total + free) / comp_total);
                for (0..sizes.len) |i| {
                    if (compressible[i]) sizes[i] = basis[i] * scale;
                }
            }
        }
        return sizes;
    }

    /// Scroll: children stack vertically at their intrinsic heights,
    /// offset by scrollTop; the renderer clips to the scroll rect.
    fn arrangeScroll(self: *LayoutEngine, node: *RenderNode, cx: f32, cy: f32, cw: f32, ch: f32, result: *LayoutResult) Allocator.Error!void {
        const gap = node.props.gap orelse 0;
        var y_cursor = cy - (node.props.scroll_top orelse 0);
        for (node.children.items) |child| {
            const m = try self.measure(child, cw, ch);
            try self.arrange(child, cx, @round(y_cursor), cw, @round(m.h), result);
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
    node.* = RenderNode.init(allocator, id, node_type, props);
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
