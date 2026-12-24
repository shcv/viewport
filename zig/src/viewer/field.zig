//! Field geometry shared by pointer input, navigation and both painters.
//! A value, unlike a label, preserves every space. Long lines scroll to
//! keep the caret visible. Coordinates are in logical units throughout.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const layout = @import("layout.zig");
const text = @import("text_stack.zig");
const editing = @import("editor.zig");
const Span = text.Span;
const Editor = editing.Editor;
const Rect = types.ComputedLayout;

pub const Mark = struct {
    rect: Rect,
    kind: enum { selection, preedit, caret },
};

pub const Line = struct {
    start: usize,
    value: []const u8,
    spans: []const Span,
    y: f32,
    /// Dots, in a password field. Offsets are always in the real value.
    dots: ?[]const u8 = null,

    pub fn shown(self: Line) []const u8 {
        return self.dots orelse self.value;
    }

    pub fn end(self: Line) usize {
        return self.start + self.value.len;
    }

    fn xFor(self: Line, offset: usize) f32 {
        for (self.spans) |s| {
            if (offset < self.start + s.end) return s.leading;
        }
        return if (self.spans.len == 0) 0 else self.spans[self.spans.len - 1].trailing;
    }

    /// Choose the nearer visual edge even in a run of opposite direction.
    pub fn hit(self: Line, x: f32) usize {
        var best: f32 = std.math.inf(f32);
        var index: usize = 0;
        for (self.spans) |s| {
            for ([_]f32{ s.leading, s.trailing }, [_]usize{ s.start, s.end }) |edge, at| {
                const distance = @abs(x - edge);
                if (distance < best) {
                    best = distance;
                    index = at;
                }
            }
        }
        return self.start + index;
    }

    pub fn wordAt(self: Line, x: f32) editing.Selection {
        var word: ?usize = null;
        for (self.spans) |s| {
            if (x >= @min(s.leading, s.trailing) and x < @max(s.leading, s.trailing)) {
                word = s.word;
                break;
            }
        }
        const start = word orelse return .at(self.hit(x));
        var last = start;
        for (self.spans) |s| {
            if (s.word == start) last = s.end;
        }
        return .{ .anchor = self.start + start, .caret = self.start + last };
    }
};

pub const View = struct {
    clip: Rect,
    x: f32,
    line_height: f32,
    lines: []Line,
    marks: []const Mark = &.{},
    caret: Rect = .{},

    pub fn rowAt(self: View, y: f32) usize {
        const raw = @floor((y - self.lines[0].y) / self.line_height);
        return @intFromFloat(@min(@as(f32, @floatFromInt(self.lines.len - 1)), @max(0, raw)));
    }

    pub fn rowOf(self: View, offset: usize) usize {
        for (self.lines, 0..) |line, i| {
            if (offset <= line.end()) return i;
        }
        return self.lines.len - 1;
    }

    pub fn hit(self: View, x: f32, y: f32) usize {
        return self.lines[self.rowAt(y)].hit(x - self.x);
    }

    pub fn point(self: View, ed: *Editor, x: f32, y: f32, extend: bool, clicks: u32) void {
        if (clicks >= 3) return ed.selectAll();
        if (clicks == 2) {
            const range = self.lines[self.rowAt(y)].wordAt(x - self.x);
            return ed.select(range.anchor, range.caret);
        }
        ed.move(self.hit(x, y), extend);
    }

    pub fn vertical(self: View, ed: *Editor, down: bool, extend: bool) void {
        const row = self.rowOf(ed.current.selection.caret);
        const next = if (down) @min(self.lines.len - 1, row + 1) else row -| 1;
        const x = ed.preferred_x orelse self.caret.x - self.x;
        ed.move(self.lines[next].hit(x), extend);
        ed.preferred_x = x;
    }

    /// Pass a scratch arena. Only the focused field needs caret stops.
    pub fn build(a: Allocator, node: *const types.RenderNode, stack: ?*const text.TextStack, editor: ?*Editor) !View {
        const rect = node.computed_layout orelse Rect{};
        const ins = layout.inputInsets(node);
        const opts = layout.baseOptions(stack, node);
        const multiline = node.props.multiline orelse false;
        const value = if (editor) |ed| ed.display().text else node.props.value orelse "";
        const line_height = if (stack) |s| s.measureLine("", opts).line_height else layout.LINE_HEIGHT * layout.scaleFor(opts.size);
        const y = rect.y + if (stack == null or multiline) layout.inputTextTop(node) else @round((rect.height - line_height) / 2);
        const x = rect.x + ins.left;
        var lines: std.ArrayList(Line) = .empty;
        var parts = std.mem.splitScalar(u8, value, '\n');
        var start: usize = 0;
        while (parts.next()) |part| {
            const content = if (multiline) part else value;
            const hide = (node.props.secret orelse false) and content.len > 0;
            const dots: ?[]const u8 = if (hide) try dotsFor(a, stack, content) else null;
            const spans = if (editor == null) &.{} else if (dots) |d| try dotSpans(a, stack, content, d, opts) else try caretSpans(a, stack, content, opts);
            const row: f32 = @floatFromInt(lines.items.len);
            try lines.append(a, .{ .start = start, .value = if (value.len == 0) node.props.placeholder orelse "" else content, .spans = spans, .y = y + row * line_height, .dots = dots });
            if (!multiline) break;
            start += part.len + 1;
        }
        // Preserve the legacy bitmap field's one-pixel inner clip for
        // unfocused, unstyled inputs (part of the reference pixel corpus).
        const legacy = editor == null and node.look.padding == null and stack == null;
        var view: View = .{
            .clip = .{
                .x = if (legacy) rect.x + 1 else x,
                .y = rect.y + 1,
                .width = @max(0, rect.width - (if (legacy) 2 else ins.left + ins.right)),
                .height = @max(0, rect.height - 2),
            },
            .x = x,
            .line_height = line_height,
            .lines = lines.items,
        };
        const ed = editor orelse return view;
        const sel = ed.display().selection;
        const line = view.lines[view.rowOf(sel.caret)];
        const pen = line.xFor(sel.caret);
        const width = @max(1, view.clip.width - 1);
        var extent = pen;
        for (line.spans) |s| extent = @max(extent, s.leading, s.trailing);
        ed.scroll_x = @max(0, pen - width, @min(ed.scroll_x, pen, extent - width));
        const height = @max(line_height, rect.height - ins.top - ins.bottom);
        const total = @as(f32, @floatFromInt(view.lines.len)) * line_height;
        ed.scroll_y = @max(0, line.y - y + line_height - height, @min(ed.scroll_y, line.y - y, total - height));
        view.x -= ed.scroll_x;
        view.caret = .{ .x = view.x + pen, .y = line.y - ed.scroll_y, .width = 1, .height = line_height };
        const selection = ed.composition() orelse sel;
        var marks: std.ArrayList(Mark) = .empty;
        for (view.lines) |*l| {
            l.y -= ed.scroll_y;
            if (selection.empty() or selection.lo() >= l.end() or selection.hi() <= l.start) continue;
            for (l.spans) |s| {
                if (l.start + s.end <= selection.lo() or l.start + s.start >= selection.hi()) continue;
                const composing = ed.preedit != null;
                const left = view.x + @min(s.leading, s.trailing);
                const right = view.x + @max(s.leading, s.trailing);
                // Merge adjacent rectangles so scaled glyph edges never
                // leave seams or double-blend inside the selection.
                const top = if (composing) l.y + line_height - 1 else l.y;
                if (marks.items.len > 0) {
                    const prev = &marks.items[marks.items.len - 1].rect;
                    if (prev.y == top and left <= prev.x + prev.width + 0.01 and right >= prev.x - 0.01) {
                        const end = @max(right, prev.x + prev.width);
                        prev.x = @min(prev.x, left);
                        prev.width = end - prev.x;
                        continue;
                    }
                }
                try marks.append(a, .{
                    .rect = .{ .x = left, .y = top, .width = right - left, .height = if (composing) 1 else line_height },
                    .kind = if (composing) .preedit else .selection,
                });
            }
        }
        if (sel.empty() and (ed.caret_visible or ed.preedit != null)) try marks.append(a, .{ .rect = view.caret, .kind = .caret });
        view.marks = marks.items;
        return view;
    }
};

/// One for each character. The bitmap font has only ASCII.
fn dotsFor(a: Allocator, stack: ?*const text.TextStack, value: []const u8) ![]const u8 {
    const dot = if (stack == null) "*" else "•";
    const out = try a.alloc(u8, dot.len * try std.unicode.utf8CountCodepoints(value));
    for (out, 0..) |*b, i| b.* = dot[i % dot.len];
    return out;
}

/// Caret stops at the dots, for offsets in the value. All of it is one word,
/// so that a double-click does not show where the spaces are.
fn dotSpans(a: Allocator, stack: ?*const text.TextStack, value: []const u8, dots: []const u8, opts: text.ShapeOptions) ![]const Span {
    const out = try a.dupe(Span, try caretSpans(a, stack, dots, opts));
    var it = (try std.unicode.Utf8View.init(value)).iterator();
    var at: usize = 0;
    for (out) |*s| {
        s.start = at;
        at += (it.nextCodepointSlice() orelse break).len;
        s.end = at;
        s.word = 0;
    }
    return out;
}

/// Stacks without Unicode segmentation get a codepoint fallback. Keep
/// combining accents, variation selectors and joined emoji together.
pub fn caretSpans(a: Allocator, stack: ?*const text.TextStack, value: []const u8, opts: text.ShapeOptions) ![]const Span {
    if (stack) |s| if (s.spansFn) |get| return get(s.ptr, a, value, opts);
    var list: std.ArrayList(Span) = .empty;
    var it = (try std.unicode.Utf8View.init(value)).iterator();
    var pen: f32 = 0;
    var pos: usize = 0;
    var joined = false;
    var prior: u8 = 0;
    var word: usize = 0;
    while (it.nextCodepointSlice()) |bytes| {
        const cp = try std.unicode.utf8Decode(bytes);
        const combine = switch (cp) {
            0x300...0x36f, 0x1ab0...0x1aff, 0x1dc0...0x1dff, 0x200d, 0x20d0...0x20ff, 0xfe00...0xfe0f, 0x1f3fb...0x1f3ff => true,
            else => joined,
        };
        joined = cp == 0x200d;
        const advance = if (stack) |s| s.measureLine(bytes, opts).width else layout.ADVANCE * layout.scaleFor(opts.size);
        const start = pos;
        pos += bytes.len;
        if (combine and list.items.len != 0) {
            const last = &list.items[list.items.len - 1];
            last.end = pos;
            last.trailing += advance;
        } else {
            const kind: u8 = if (std.ascii.isWhitespace(bytes[0])) 1 else if (cp >= 128 or std.ascii.isAlphanumeric(bytes[0]) or cp == '_') 2 else 3;
            if (kind != prior or kind == 3) word = start;
            prior = kind;
            try list.append(a, .{ .start = start, .end = pos, .leading = pen, .trailing = pen + advance, .word = word });
        }
        pen += advance;
    }
    return list.items;
}

test "caret visibility, double-click and drag use the same geometry as drawing" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var n = try types.RenderNode.init(t.allocator, 1, .input, .{});
    n.computed_layout = .{ .width = 40, .height = 22 };
    var e = try Editor.init(t.allocator, 1, "ábc 123456", false);
    defer e.deinit();
    const last = try View.build(arena.allocator(), &n, null, &e);
    try t.expect(last.caret.x <= last.clip.x + last.clip.width - 1);
    try t.expect(e.scroll_x > 0);
    e.select(0, 0);
    const first = try View.build(arena.allocator(), &n, null, &e);
    try t.expectEqual(@as(f32, 0), e.scroll_x);
    first.point(&e, first.x + 10, 8, false, 1);
    try t.expectEqual(@as(usize, 3), e.current.selection.caret);
    first.point(&e, first.x + 10, 8, false, 2);
    try t.expectEqualStrings("ábc", e.selected());
    const selected = try View.build(arena.allocator(), &n, null, &e);
    try t.expectEqual(@as(usize, 1), selected.marks.len);
    try t.expectEqual(@as(f32, 24), selected.marks[0].rect.width);
}
