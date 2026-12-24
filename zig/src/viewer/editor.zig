//! Local text entry for an input element. The owner supplies committed
//! UTF-8, never synthesizes text from key names, and keeps IME preedit
//! separate from both the published value and the undo history.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const Span = @import("text_stack.zig").Span;

pub const Selection = struct {
    anchor: usize = 0,
    caret: usize = 0,

    pub fn at(pos: usize) Selection {
        return .{ .anchor = pos, .caret = pos };
    }

    pub fn lo(self: Selection) usize {
        return @min(self.anchor, self.caret);
    }

    pub fn hi(self: Selection) usize {
        return @max(self.anchor, self.caret);
    }

    pub fn empty(self: Selection) bool {
        return self.anchor == self.caret;
    }
};

const Snapshot = struct {
    text: []const u8,
    selection: Selection,
};

/// Two bounded stacks, each with at most 64 entries and 1 MiB of text.
const History = struct {
    items: std.ArrayList(Snapshot) = .empty,
    bytes: usize = 0,

    fn clear(self: *History, a: Allocator) void {
        for (self.items.items) |item| a.free(item.text);
        self.items.clearRetainingCapacity();
        self.bytes = 0;
    }

    fn deinit(self: *History, a: Allocator) void {
        self.clear(a);
        self.items.deinit(a);
    }

    fn push(self: *History, a: Allocator, s: Snapshot) !void {
        try self.items.append(a, s);
        self.bytes += s.text.len;
        while (self.items.items.len > 64 or self.bytes > 1024 * 1024) {
            const old = self.items.orderedRemove(0);
            self.bytes -= old.text.len;
            a.free(old.text);
        }
    }

    fn pop(self: *History) Snapshot {
        const item = self.items.pop().?;
        self.bytes -= item.text.len;
        return item;
    }
};

pub const Editor = struct {
    allocator: Allocator,
    id: u32,
    current: Snapshot,
    multiline: bool,
    undo: History = .{},
    redo: History = .{},
    typing: bool = false,
    preedit: ?Snapshot = null,
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    preferred_x: ?f32 = null,
    caret_visible: bool = true,
    /// The most code points a person can enter.
    limit: ?u32 = null,

    pub fn init(a: Allocator, id: u32, value: []const u8, multiline: bool) !Editor {
        if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidUtf8;
        return .{
            .allocator = a,
            .id = id,
            .current = .{ .text = try a.dupe(u8, value), .selection = .at(value.len) },
            .multiline = multiline,
        };
    }

    pub fn deinit(self: *Editor) void {
        self.allocator.free(self.current.text);
        self.cancelPreedit();
        self.undo.deinit(self.allocator);
        self.redo.deinit(self.allocator);
    }

    pub fn hasHistory(self: *const Editor) bool {
        return self.undo.items.items.len + self.redo.items.items.len != 0;
    }

    pub fn display(self: *const Editor) Snapshot {
        return self.preedit orelse self.current;
    }

    pub fn selected(self: *const Editor) []const u8 {
        const s = self.current.selection;
        return self.current.text[s.lo()..s.hi()];
    }

    pub fn cancelPreedit(self: *Editor) void {
        if (self.preedit) |p| self.allocator.free(p.text);
        self.preedit = null;
    }

    /// Host offsets are bytes, clamped to a valid UTF-8 boundary.
    pub fn select(self: *Editor, anchor: usize, caret: usize) void {
        self.cancelPreedit();
        self.current.selection = .{ .anchor = boundary(self.current.text, anchor), .caret = boundary(self.current.text, caret) };
        self.typing = false;
        self.preferred_x = null;
        self.caret_visible = true;
    }

    pub fn move(self: *Editor, pos: usize, extend: bool) void {
        self.select(if (extend) self.current.selection.anchor else pos, pos);
    }

    pub fn selectAll(self: *Editor) void {
        self.select(0, self.current.text.len);
    }

    /// Build a new value without invalidating any borrowed slices on failure.
    fn replaced(self: *Editor, range: Selection, whole: []const u8) !Snapshot {
        if (!std.unicode.utf8ValidateSlice(whole)) return error.InvalidUtf8;
        const now = self.current.text;
        const insertion = if (self.limit) |limit| fitting(whole, limit -| (count(now[0..range.lo()]) + count(now[range.hi()..]))) else whole;
        const kept = now.len - (range.hi() - range.lo());
        const buf = try self.allocator.alloc(u8, kept + insertion.len);
        errdefer self.allocator.free(buf);
        @memcpy(buf[0..range.lo()], now[0..range.lo()]);
        var pos = range.lo();
        for (insertion, 0..) |ch, i| {
            if (ch == 0 or (ch == '\r' and i + 1 < insertion.len and insertion[i + 1] == '\n')) continue;
            buf[pos] = switch (ch) {
                '\n', '\r' => if (self.multiline) '\n' else ' ',
                '\t' => if (self.multiline) '\t' else ' ',
                else => ch,
            };
            pos += 1;
        }
        const len = pos + now.len - range.hi();
        @memcpy(buf[pos..len], now[range.hi()..]);
        return .{ .text = if (len != buf.len) try self.allocator.realloc(buf, len) else buf, .selection = .at(pos) };
    }

    pub fn compose(self: *Editor, value: []const u8, caret: ?usize) !void {
        if (value.len == 0) return self.cancelPreedit();
        var preview = try self.replaced(self.current.selection, value);
        if (caret) |at| {
            const pos = self.current.selection.lo() + @min(at, value.len);
            preview.selection = .at(boundary(preview.text, @min(pos, preview.selection.caret)));
        }
        self.cancelPreedit();
        self.preedit = preview;
        self.typing = false;
        self.caret_visible = true;
    }

    pub fn composition(self: *const Editor) ?Selection {
        const p = self.preedit orelse return null;
        return .{ .anchor = self.current.selection.lo(), .caret = p.text.len - (self.current.text.len - self.current.selection.hi()) };
    }

    /// Insert at the selection. Adjacent typed characters are one undo
    /// unit. Navigation, paste, completion and IME each break that unit.
    pub fn insert(self: *Editor, value: []const u8, source: types.TextSource) !bool {
        return self.replace(self.current.selection, value, source == .keyboard and value.len > 0 and !std.mem.eql(u8, value, "\n"));
    }

    pub fn replace(self: *Editor, range: Selection, value: []const u8, typing: bool) !bool {
        const bounded: Selection = .{ .anchor = boundary(self.current.text, range.anchor), .caret = boundary(self.current.text, range.caret) };
        const next = try self.replaced(bounded, value);
        errdefer self.allocator.free(next.text);
        self.cancelPreedit();
        self.caret_visible = true;
        self.preferred_x = null;
        if (std.mem.eql(u8, self.current.text, next.text)) {
            self.allocator.free(next.text);
            self.current.selection = next.selection;
            self.typing = false;
            return false;
        }
        if (typing and self.typing and range.empty() and range.caret == self.current.selection.caret) {
            self.allocator.free(self.current.text);
        } else {
            try self.undo.push(self.allocator, self.current);
        }
        self.redo.clear(self.allocator);
        self.current = next;
        self.typing = typing;
        return true;
    }

    pub fn restore(self: *Editor, redo: bool) !bool {
        self.cancelPreedit();
        const from = if (redo) &self.redo else &self.undo;
        const to = if (redo) &self.undo else &self.redo;
        if (from.items.items.len == 0) return false;
        try to.push(self.allocator, self.current);
        self.current = from.pop();
        self.typing = false;
        self.preferred_x = null;
        self.caret_visible = true;
        return true;
    }
};

fn count(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

/// As much of the start of valid UTF-8 as `most` code points hold.
pub fn fitting(text: []const u8, most: usize) []const u8 {
    var it: std.unicode.Utf8Iterator = .{ .bytes = text, .i = 0 };
    for (0..most) |_| if (it.nextCodepointSlice() == null) break;
    return text[0..it.i];
}

fn boundary(text: []const u8, offset: usize) usize {
    var n = @min(text.len, offset);
    while (n != 0 and n < text.len and text[n] & 0xc0 == 0x80) n -= 1;
    return n;
}

/// Spans are in logical order. Each points at the start of its word.
/// Whitespace separates words when moving by a word in either direction.
pub fn adjacent(text: []const u8, spans: []const Span, caret: usize, right: bool, word: bool) usize {
    if (right) {
        for (spans, 0..) |s, i| {
            if (s.end <= caret) continue;
            if (!word) return s.end;
            for (spans[i + 1 ..]) |next| {
                if (next.word != s.word and !std.ascii.isWhitespace(text[next.start])) return next.start;
            }
            break;
        }
        return text.len;
    }
    var i = spans.len;
    while (i != 0) {
        i -= 1;
        const s = spans[i];
        if (s.start >= caret) continue;
        if (!word) return s.start;
        if (!std.ascii.isWhitespace(text[s.start])) return s.word;
    }
    return 0;
}

const testing = std.testing;

test "selection, paste and IME preserve the committed value until confirmation" {
    var ed = try Editor.init(testing.allocator, 10, "café", false);
    defer ed.deinit();
    ed.select(9, 4);
    try testing.expectEqualStrings("é", ed.selected());
    try ed.compose("とう", 3);
    try testing.expectEqualStrings("cafとう", ed.display().text);
    try testing.expectEqualStrings("café", ed.current.text);
    try testing.expectEqual(@as(usize, 6), ed.display().selection.caret);
    try testing.expect(try ed.insert("東", .ime));
    try testing.expectEqualStrings("caf東", ed.current.text);
    try testing.expect(try ed.restore(false));
    try testing.expectEqualStrings("é", ed.selected());
    try testing.expect(try ed.restore(true));
    ed.selectAll();
    try testing.expect(try ed.insert("8'\r\n1 1/8\"", .paste));
    try testing.expectEqualStrings("8' 1 1/8\"", ed.current.text);
    try testing.expectError(error.InvalidUtf8, ed.insert("\xff", .keyboard));
    try testing.expectEqualStrings("8' 1 1/8\"", ed.current.text);
}

test "undo groups typing and discards the redo branch after a new edit" {
    var ed = try Editor.init(testing.allocator, 10, "x", false);
    defer ed.deinit();
    ed.selectAll();
    for ([_][]const u8{ "a", "b", "c" }) |v| try testing.expect(try ed.insert(v, .keyboard));
    try testing.expect(try ed.restore(false));
    try testing.expectEqualStrings("x", ed.selected());
    try testing.expect(!try ed.restore(false));
    try testing.expect(try ed.insert("new", .paste));
    try testing.expect(!try ed.restore(true));
    for (0..95) |_| _ = try ed.insert("a", .paste);
    try testing.expectEqual(@as(usize, 64), ed.undo.items.items.len);
}
