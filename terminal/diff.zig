//! Reads what `diff -u` and `git diff` print, as rows with a layout of their
//! own. The terminal knows nothing about diffs.
const std = @import("std");
const vp = @import("viewport");
const data = vp.data;
const Value = data.Value;
const Allocator = std.mem.Allocator;
const Token = vp.slots.TokenSlot;

const FIELDS = [_]data.Field{
    .{ .name = "file", .id = 1 },
    .{ .name = "old", .id = 2, .kind = .whole },
    .{ .name = "new", .id = 3, .kind = .whole },
    .{ .name = "change", .id = 4 },
    .{ .name = "text", .id = 5 },
};

/// Whether it begins like one.
pub fn is(bytes: []const u8) bool {
    var i: usize = 0;
    // Skip colors, and the message of a commit.
    var lines: usize = 0;
    while (i < bytes.len and lines < 200) : (lines += 1) {
        const end = std.mem.indexOfScalarPos(u8, bytes, i, '\n') orelse bytes.len;
        var buffer: [256]u8 = undefined;
        const line = plain(&buffer, bytes[i..@min(end, i + buffer.len)]);
        if (std.mem.startsWith(u8, line, "diff --git ") or std.mem.startsWith(u8, line, "diff -") or std.mem.startsWith(u8, line, "--- ")) return true;
        if (lines == 0 and !std.mem.startsWith(u8, line, "commit ")) return false;
        i = end + 1;
    }
    return false;
}

/// Without the colors that git gives a pager. `to` is at least as long.
fn plain(to: []u8, line: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == 0x1b and i + 1 < line.len and line[i + 1] == '[') {
            i += 2;
            while (i < line.len and (line[i] < 0x40 or line[i] > 0x7e)) i += 1;
            i += 1;
            continue;
        }
        to[n] = line[i];
        n += 1;
        i += 1;
    }
    return std.mem.trimEnd(u8, to[0..n], "\r");
}

pub const Diff = struct { data: data.Data, name: []const u8 };

pub fn read(gpa: Allocator, bytes: []const u8) !Diff {
    var d: data.Data = .{ .arena = .init(gpa) };
    errdefer d.deinit();
    const a = d.arena.allocator();
    var rows: std.ArrayList([]const Value) = .empty;
    var file: []const u8 = "";
    var from: []const u8 = "";
    var old: i64 = 0;
    var new: i64 = 0;
    // What is left of a hunk. Inside one, a line that begins with "---" is text.
    var left = [2]i64{ 0, 0 };
    var files: usize = 0;
    var added: usize = 0;
    var gone: usize = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        if (raw.len == 0 and lines.peek() == null) break;
        const line = plain(try a.alloc(u8, raw.len), raw);
        if (left[0] > 0 or left[1] > 0) {
            const kind: u8 = if (line.len > 0) line[0] else ' ';
            const text = try expand(a, if (line.len > 0) line[1..] else "");
            switch (kind) {
                '+' => {
                    try put(a, &rows, file, null, new, "added", text);
                    new += 1;
                    left[1] -= 1;
                    added += 1;
                    continue;
                },
                '-' => {
                    try put(a, &rows, file, old, null, "removed", text);
                    old += 1;
                    left[0] -= 1;
                    gone += 1;
                    continue;
                },
                ' ' => {
                    try put(a, &rows, file, old, new, "same", text);
                    old += 1;
                    new += 1;
                    left[0] -= 1;
                    left[1] -= 1;
                    continue;
                },
                '\\' => continue,
                else => left = .{ 0, 0 },
            }
        }
        if (std.mem.startsWith(u8, line, "@@ -")) {
            var parts = std.mem.tokenizeAny(u8, line[4..], " +");
            const was = range(parts.next() orelse "") orelse return error.BadDiff;
            const now = range(parts.next() orelse "") orelse return error.BadDiff;
            old = was[0];
            new = now[0];
            left = .{ was[1], now[1] };
            const inside = if (std.mem.indexOfPos(u8, line, 4, "@@")) |at| std.mem.trim(u8, line[at + 2 ..], " ") else "";
            try put(a, &rows, file, null, null, "part", if (inside.len > 0) try expand(a, inside) else "…");
        } else if (std.mem.startsWith(u8, line, "--- ")) {
            from = name(line[4..]);
        } else if (std.mem.startsWith(u8, line, "+++ ")) {
            const to = name(line[4..]);
            file = if (std.mem.eql(u8, to, "/dev/null")) from else to;
            files += 1;
            const what = if (std.mem.eql(u8, to, "/dev/null")) " (deleted)" else if (std.mem.eql(u8, from, "/dev/null")) " (new)" else "";
            try put(a, &rows, file, null, null, "file", try std.fmt.allocPrint(a, "{s}{s}", .{ file, what }));
        } else if (std.mem.startsWith(u8, line, "Binary files ") or std.mem.startsWith(u8, line, "rename ") or std.mem.startsWith(u8, line, "old mode ") or std.mem.startsWith(u8, line, "new mode ")) {
            try put(a, &rows, "", null, null, "note", line);
        } else if (files == 0 and line.len > 0 and !std.mem.startsWith(u8, line, "diff ") and !std.mem.startsWith(u8, line, "index ") and !std.mem.startsWith(u8, line, "new file ")) {
            // The message of a commit.
            try put(a, &rows, "", null, null, "note", try expand(a, line));
        }
    }
    if (rows.items.len == 0) return error.Empty;
    d.fields = try a.dupe(data.Field, &FIELDS);
    d.rows = rows.items;
    d.view = try vp.design.encode(a, layout);
    d.measure();
    return .{ .data = d, .name = try std.fmt.allocPrint(a, "{d} files, {d} lines added, {d} removed", .{ files, added, gone }) };
}

fn put(a: Allocator, rows: *std.ArrayList([]const Value), file: []const u8, old: ?i64, new: ?i64, change: []const u8, text: []const u8) !void {
    const row = try a.dupe(Value, &.{
        .{ .text = try valid(a, file) },
        if (old) |n| .{ .whole = n } else .none,
        if (new) |n| .{ .whole = n } else .none,
        .{ .text = change },
        .{ .text = try valid(a, text) },
    });
    try rows.append(a, row);
}

/// Files can have any bytes.
fn valid(a: Allocator, s: []const u8) ![]const u8 {
    return if (std.unicode.utf8ValidateSlice(s)) s else std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(s)});
}

fn expand(a: Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\t') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    for (s) |b| if (b == '\t') try out.appendNTimes(a, ' ', 4 - out.items.len % 4) else try out.append(a, b);
    return out.items;
}

fn range(s: []const u8) ?[2]i64 {
    var parts = std.mem.splitScalar(u8, s, ',');
    const at = std.fmt.parseInt(u31, parts.first(), 10) catch return null;
    return .{ at, if (parts.next()) |n| std.fmt.parseInt(u31, n, 10) catch return null else 1 };
}

fn name(s: []const u8) []const u8 {
    const n = s[0 .. std.mem.indexOfScalar(u8, s, '\t') orelse s.len];
    return if (std.mem.startsWith(u8, n, "a/") or std.mem.startsWith(u8, n, "b/")) n[2..] else n;
}

const muted: vp.types.ColorRef = .token(Token.text_secondary);
const number: vp.types.NodeProps = .{ .face = "mono", .size = 12, .color = muted, .text_align = .right, .width = .{ .number = 36 } };
var numbers = [2][1]vp.VNode{
    .{.{ .id = 11, .node_type = .text, .props = number, .children = &.{} }},
    .{.{ .id = 12, .node_type = .text, .props = number, .children = &.{} }},
};
// A box for each, since text without words takes no space.
const place: vp.types.NodeProps = .{ .direction = .row, .width = .{ .number = 36 } };
var parts_ = [_]vp.VNode{
    .{ .id = 2, .node_type = .box, .props = place, .children = &numbers[0] },
    .{ .id = 3, .node_type = .box, .props = place, .children = &numbers[1] },
    .{ .id = 4, .node_type = .text, .props = .{ .face = "mono", .size = 13, .flex = 1, .text_overflow = .ellipsis }, .children = &.{} },
};
const Choice = vp.design.Bind.Choice;
const layout: vp.design.Design = .{
    .height = 20,
    .root = .{ .id = 1, .node_type = .box, .props = .{ .direction = .row, .@"align" = .center, .gap = 10, .height = .{ .number = 20 }, .padding = .{ .axis = .{ 0, 8 } } }, .children = &parts_ },
    .binds = &.{
        // The same in a light and a dark window, because they let it through.
        .{ .node = 1, .to = .background, .field = 4, .choices = &[_]Choice{
            .{ .when = "added", .color = .{ .literal = "#2ea04333" } },
            .{ .when = "removed", .color = .{ .literal = "#f8514933" } },
            .{ .when = "file", .color = .token(Token.border) },
        } },
        .{ .node = 11, .to = .content, .field = 2 },
        .{ .node = 12, .to = .content, .field = 3 },
        .{ .node = 4, .to = .content, .field = 5 },
        .{ .node = 4, .to = .color, .field = 4, .choices = &[_]Choice{
            .{ .when = "part", .color = .token(Token.accent) },
            .{ .when = "note", .color = muted },
        } },
    },
};

const t = std.testing;

test "a diff as rows" {
    const input = "commit abc\n\n    say more\n\n\x1b[1mdiff --git a/x.c b/x.c\x1b[m\nindex 1..2 100644\n--- a/x.c\n+++ b/x.c\n" ++
        "\x1b[36m@@ -10,3 +10,3 @@\x1b[m int main\n \tsame\n\x1b[31m---- gone\x1b[m\n+++ here\n end\n\\ No newline at end of file\n" ++
        "diff --git a/y b/y\n--- /dev/null\n+++ b/y\n@@ -0,0 +1 @@\n+\xff\n";
    try t.expect(is(input) and is("--- a\n+++ b\n") and !is("a,b\n1,2\n") and !is(""));
    var got = try read(t.allocator, input);
    defer got.data.deinit();
    try t.expectEqualStrings("2 files, 2 lines added, 1 removed", got.name);
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try data.write(t.allocator, &out.writer, &got.data, .{});
    try t.expectEqualStrings(
        \\file  old  new  change   text
        \\                note     commit abc
        \\                note         say more
        \\x.c             file     x.c
        \\x.c             part     int main
        \\x.c    10   10  same         same
        \\x.c    11       removed  --- gone
        \\x.c         11  added    ++ here
        \\x.c    12   12  same     end
        \\y               file     y (new)
        \\y               part     …
        \\y            1  added    �
        \\
    , out.written());
    // As it arrives in the terminal, with its layout.
    const sent = try data.snapshot(t.allocator, &got.data);
    defer t.allocator.free(sent);
    var back = try data.read(t.allocator, .isoform, sent);
    defer back.deinit();
    const d = try vp.design.decode(back.arena.allocator(), back.view.?);
    try t.expectEqual(20, d.height);
}
