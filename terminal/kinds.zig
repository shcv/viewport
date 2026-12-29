//! What a file is, by its first bytes, and by its name only where those say
//! nothing. Kinds are media types, as on the web.
const std = @import("std");
const data = @import("viewport").data;
const diff = @import("diff.zig");

pub const MODULE = "application/wasm";
pub const TEXT = "text/plain";
pub const UNKNOWN = "application/octet-stream";

/// Kinds that are data with a shape, which tables and trees show.
const shaped = [_]struct { []const u8, data.Format }{
    .{ "application/json", .json },
    .{ "text/csv", .csv },
    .{ "text/tab-separated-values", .tsv },
    .{ "application/x-isoform", .isoform },
};
pub const DIFF = "text/x-diff";

const Start = struct { []const u8, usize, []const u8 };
const starts = [_]Start{
    .{ MODULE, 0, "\x00asm" },
    .{ "image/png", 0, "\x89PNG\r\n\x1a\n" },
    .{ "image/jpeg", 0, "\xff\xd8\xff" },
    .{ "image/gif", 0, "GIF87a" },
    .{ "image/gif", 0, "GIF89a" },
    .{ "image/webp", 8, "WEBPVP8" },
    .{ "application/pdf", 0, "%PDF-" },
    .{ "video/webm", 0, "\x1a\x45\xdf\xa3" },
    .{ "audio/flac", 0, "fLaC" },
    .{ "audio/mpeg", 0, "ID3" },
    .{ "application/ogg", 0, "OggS" },
    .{ "application/zip", 0, "PK\x03\x04" },
    .{ "application/gzip", 0, "\x1f\x8b" },
    .{ "application/x-executable", 0, "\x7fELF" },
    .{ "text/x-script", 0, "#!" },
};
const ends = [_][2][]const u8{ .{ ".svg", "image/svg+xml" }, .{ ".html", "text/html" }, .{ ".htm", "text/html" }, .{ ".md", "text/markdown" }, .{ ".csv", "text/csv" }, .{ ".tsv", "text/tab-separated-values" }, .{ ".json", "application/json" }, .{ ".jsonl", "application/json" }, .{ ".diff", DIFF }, .{ ".patch", DIFF } };

pub fn of(name: []const u8, bytes: []const u8) []const u8 {
    for (starts) |s| if (bytes.len >= s[1] and std.mem.startsWith(u8, bytes[s[1]..], s[2])) return s[0];
    if (bytes.len > 12 and std.mem.eql(u8, bytes[4..8], "ftyp")) return if (std.mem.startsWith(u8, bytes[8..], "avif")) "image/avif" else if (std.mem.startsWith(u8, bytes[8..], "hei")) "image/heic" else if (std.mem.startsWith(u8, bytes[8..], "M4A")) "audio/mp4" else "video/mp4";
    if (bytes.len > 26 and std.mem.startsWith(u8, bytes, "BM") and std.mem.readInt(u32, bytes[2..6], .little) == bytes.len) return "image/bmp";
    // What follows is text, or the snapshot of data.
    if (diff.is(bytes)) return DIFF;
    for (ends) |e| if (std.ascii.endsWithIgnoreCase(name, e[0])) return e[1];
    if (data.guess(if (name.len > 0) name else null, bytes)) |format| for (shaped) |s| if (s[1] == format) return s[0];
    const some = bytes[0..@min(bytes.len, 64 << 10)];
    if (std.mem.indexOfScalar(u8, some, 0) != null) return UNKNOWN;
    return TEXT;
}

pub fn isData(kind: []const u8) bool {
    if (std.mem.eql(u8, kind, DIFF)) return true;
    return for (shaped) |s| {
        if (std.mem.eql(u8, s[0], kind)) break true;
    } else false;
}

/// "image/*" and "*" fit several.
pub fn fits(pattern: []const u8, kind: []const u8) bool {
    if (std.mem.endsWith(u8, pattern, "*")) return std.mem.startsWith(u8, kind, pattern[0 .. pattern.len - 1]);
    return std.mem.eql(u8, pattern, kind);
}

/// Letters, digits and what else such a type has.
pub fn valid(kind: []const u8) bool {
    if (kind.len == 0 or kind.len > 100 or std.mem.indexOfScalar(u8, kind, '/') == null) return false;
    for (kind) |b| if (!std.ascii.isAlphanumeric(b) and std.mem.indexOfScalar(u8, "/+-._", b) == null) return false;
    return true;
}

/// How large a picture is, to leave room for it before it is decoded.
pub fn size(bytes: []const u8) ?[2]u32 {
    const kind = of("", bytes[0..@min(bytes.len, 64)]);
    if (std.mem.eql(u8, kind, "image/png") and bytes.len >= 24) return .{ std.mem.readInt(u32, bytes[16..20], .big), std.mem.readInt(u32, bytes[20..24], .big) };
    if (std.mem.eql(u8, kind, "image/gif") and bytes.len >= 10) return .{ std.mem.readInt(u16, bytes[6..8], .little), std.mem.readInt(u16, bytes[8..10], .little) };
    if (std.mem.eql(u8, kind, "image/jpeg")) {
        var at: usize = 2;
        while (at + 9 <= bytes.len and bytes[at] == 0xff) {
            const marker = bytes[at + 1];
            if (marker == 0xff) {
                at += 1;
                continue;
            }
            const frame = marker >= 0xc0 and marker <= 0xcf and marker != 0xc4 and marker != 0xc8 and marker != 0xcc;
            if (frame) return .{ std.mem.readInt(u16, bytes[at + 7 ..][0..2], .big), std.mem.readInt(u16, bytes[at + 5 ..][0..2], .big) };
            at += 2 + std.mem.readInt(u16, bytes[at + 2 ..][0..2], .big);
        }
    }
    return null;
}

test "what files are" {
    const t = std.testing;
    for ([_][3][]const u8{
        .{ "a.txt", "\x89PNG\r\n\x1a\n....", "image/png" },
        .{ "x", "\xff\xd8\xff\xe0..", "image/jpeg" },
        .{ "x", "RIFF\x00\x00\x00\x00WEBPVP8 ", "image/webp" },
        .{ "x", "\x00\x00\x00\x20ftypisom....", "video/mp4" },
        .{ "", "%PDF-1.7\n", "application/pdf" },
        .{ "", "{\"a\": [1, 2]}", "application/json" },
        .{ "a.csv", "a,b\n1,2\n", "text/csv" },
        .{ "a.md", "# a", "text/markdown" },
        .{ "", "just words", TEXT },
        .{ "", "a\x00b", UNKNOWN },
        .{ "", "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n", DIFF },
    }) |c| try t.expectEqualStrings(c[2], of(c[0], c[1]));
    try t.expect(fits("image/*", "image/png") and fits("*", "image/png") and !fits("image/*", "text/csv") and !fits("image/png", "image/pngx"));
    try t.expect(valid("image/svg+xml") and !valid("png") and !valid("a/b;c"));
    try t.expectEqual([2]u32{ 3, 2 }, size("\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x00\x03\x00\x00\x00\x02").?);
    try t.expectEqual([2]u32{ 5, 4 }, size("\xff\xd8\xff\xe0\x00\x04ab\xff\xc0\x00\x0b\x08\x00\x04\x00\x05\x01").?);
}
