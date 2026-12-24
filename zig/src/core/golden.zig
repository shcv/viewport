// golden.zig — Golden-vector conformance tests for the wire format.
//
// Reads the shared corpora under tests/golden/ (repo root) and verifies
// this implementation reproduces them byte-for-byte. The TypeScript
// reference generates the vectors (tests/golden/generate.ts) and verifies
// them in tests/unit/golden-vectors.test.ts; this file is the Zig side of
// the same contract.
//
// The corpus directory path is injected by build.zig as the
// "golden_paths" options module, so these tests only exist in test builds.

const std = @import("std");
const types = @import("types.zig");
const wire = @import("wire.zig");
const golden_paths = @import("golden_paths");

const HeaderVector = struct {
    name: []const u8,
    @"type": u8,
    length: u32,
    session: []const u8,
    seq: []const u8,
    hex: []const u8,
};

const HeaderCorpus = struct {
    description: []const u8 = "",
    vectors: []HeaderVector,
};

const FrameVector = struct {
    name: []const u8,
    @"type": u8,
    session: []const u8,
    seq: []const u8,
    payload_hex: []const u8,
    frame_hex: []const u8,
};

const FrameCorpus = struct {
    description: []const u8 = "",
    vectors: []FrameVector,
};

fn readCorpus(comptime T: type, allocator: std.mem.Allocator, file_name: []const u8) !std.json.Parsed(T) {
    const path = try std.fs.path.join(allocator, &.{ golden_paths.dir, file_name });
    defer allocator.free(path);

    const data = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(1 << 20));
    defer allocator.free(data);

    // alloc_always: the parsed strings must outlive `data`, freed above
    return std.json.parseFromSlice(T, allocator, data, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

fn hexAlloc(allocator: std.mem.Allocator, hex: []const u8) ![]u8 {
    const bytes = try allocator.alloc(u8, hex.len / 2);
    errdefer allocator.free(bytes);
    _ = try std.fmt.hexToBytes(bytes, hex);
    return bytes;
}

test "golden frame headers" {
    const allocator = std.testing.allocator;
    const parsed = try readCorpus(HeaderCorpus, allocator, "frame-headers.json");
    defer parsed.deinit();

    try std.testing.expect(parsed.value.vectors.len > 0);

    for (parsed.value.vectors) |v| {
        const msg_type = std.enums.fromInt(types.MessageType, v.@"type") orelse return error.InvalidEnumTag;
        const session = try std.fmt.parseInt(u64, v.session, 0);
        const seq = try std.fmt.parseInt(u64, v.seq, 0);

        // Encode must match the golden bytes exactly
        const header = wire.encodeHeader(msg_type, v.length, session, seq);
        const expected = try hexAlloc(allocator, v.hex);
        defer allocator.free(expected);
        try std.testing.expectEqualSlices(u8, expected, &header);

        // Decode of the golden bytes must recover every field
        const decoded = wire.decodeHeader(expected) orelse return error.DecodeFailed;
        try std.testing.expectEqual(msg_type, decoded.msg_type);
        try std.testing.expectEqual(v.length, decoded.length);
        try std.testing.expectEqual(session, decoded.session);
        try std.testing.expectEqual(seq, decoded.seq);
    }
}

test "golden frames" {
    const allocator = std.testing.allocator;
    const parsed = try readCorpus(FrameCorpus, allocator, "frames.json");
    defer parsed.deinit();

    try std.testing.expect(parsed.value.vectors.len > 0);

    for (parsed.value.vectors) |v| {
        const msg_type = std.enums.fromInt(types.MessageType, v.@"type") orelse return error.InvalidEnumTag;
        const session = try std.fmt.parseInt(u64, v.session, 0);
        const seq = try std.fmt.parseInt(u64, v.seq, 0);

        const payload = try hexAlloc(allocator, v.payload_hex);
        defer allocator.free(payload);
        const expected_frame = try hexAlloc(allocator, v.frame_hex);
        defer allocator.free(expected_frame);

        // Encode must match the golden frame exactly
        const frame = try wire.encodeFrame(allocator, msg_type, payload, session, seq);
        defer allocator.free(frame);
        try std.testing.expectEqualSlices(u8, expected_frame, frame);

        // Stream-parse the golden frame split inside the header to
        // exercise FrameReader buffering
        var reader = wire.FrameReader.init(allocator);
        defer reader.deinit();

        const split = @min(@as(usize, 5), expected_frame.len);
        {
            var frames = try reader.feed(expected_frame[0..split]);
            defer frames.deinit(allocator);
            try std.testing.expectEqual(@as(usize, 0), frames.items.len);
        }
        {
            var frames = try reader.feed(expected_frame[split..]);
            defer {
                for (frames.items) |f| allocator.free(@constCast(f.payload));
                frames.deinit(allocator);
            }
            try std.testing.expectEqual(@as(usize, 1), frames.items.len);
            try std.testing.expectEqual(msg_type, frames.items[0].header.msg_type);
            try std.testing.expectEqual(session, frames.items[0].header.session);
            try std.testing.expectEqual(seq, frames.items[0].header.seq);
            try std.testing.expectEqualSlices(u8, payload, frames.items[0].payload);
        }
        try std.testing.expectEqual(@as(usize, 0), reader.pendingBytes());
    }
}
