//! Addresses in plain text.
const std = @import("std");

const KINDS = [_][]const u8{ "https://", "http://", "ftp://", "file://", "ssh://", "git://", "gemini://", "mailto:" };

/// The next address from `from` on, as where it begins and ends.
pub fn next(text: []const u8, from: usize) ?[2]usize {
    var i = from;
    while (i < text.len) : (i += 1) {
        // Not in the middle of a word.
        if (i > 0 and std.ascii.isAlphanumeric(text[i - 1])) continue;
        const kind = for (KINDS) |k| {
            if (std.ascii.startsWithIgnoreCase(text[i..], k)) break k;
        } else continue;
        var end = i + kind.len;
        var round: i32 = 0;
        var square: i32 = 0;
        while (end < text.len) : (end += 1) switch (text[end]) {
            0...' ', '"', '<', '>', '`', '{', '}', '|', '\\', '^', 127 => break,
            '(' => round += 1,
            '[' => square += 1,
            // One that was not opened belongs to the text around it.
            ')' => if (round == 0) break else {
                round -= 1;
            },
            ']' => if (square == 0) break else {
                square -= 1;
            },
            else => {},
        };
        while (end > i + kind.len and std.mem.indexOfScalar(u8, ".,;:!?'*", text[end - 1]) != null) end -= 1;
        if (end > i + kind.len) return .{ i, end };
    }
    return null;
}

/// These only show a page. Others can start any program with any file.
pub fn harmless(address: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(address, "https://") or std.ascii.startsWithIgnoreCase(address, "http://") or std.ascii.startsWithIgnoreCase(address, "mailto:");
}

test "addresses end where people think they do" {
    const cases = [_][2][]const u8{
        .{ "see https://example.org/a?b=c#d.", "https://example.org/a?b=c#d" },
        .{ "(https://example.org/x_(y))", "https://example.org/x_(y)" },
        .{ "<http://example.org>, ok", "http://example.org" },
        .{ "[a](https://example.org/b)", "https://example.org/b" },
        .{ "mail mailto:me@example.org!", "mailto:me@example.org" },
    };
    for (cases) |c| {
        const at = next(c[0], 0).?;
        try std.testing.expectEqualStrings(c[1], c[0][at[0]..at[1]]);
    }
    for ([_][]const u8{ "https://", "xhttps://example.org", "example.org", "" }) |none| try std.testing.expectEqual(null, next(none, 0));
    try std.testing.expect(!harmless("file:///bin/sh"));
}
