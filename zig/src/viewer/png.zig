// png.zig — Zero-dependency PNG encoder: 8-bit RGBA, filter 0, one zlib
// IDAT stream.
//
// Deviation from ../../../src/viewer/native/png.ts: the TS encoder pipes
// scanlines through Node's `zlib.deflateSync` (a real LZ77 + Huffman
// compressor), so its IDAT bytes are a product of zlib's compression
// heuristics — not reproducible here without reimplementing zlib's
// compressor. This encoder instead wraps the raw scanlines in a minimal
// zlib stream (RFC 1950 header + Adler-32 trailer) built from DEFLATE
// "stored" blocks (RFC 1951 §3.2.4, type 0 = uncompressed): larger files,
// identical pixels, and — unlike a real compressor — trivially and
// losslessly invertible, which is what lets the test suite verify
// round-tripping without a general-purpose inflate implementation. See
// zig/CLAUDE.md for the pixel-parity status this implies (same image,
// different bytes than the TS PNGs; cross-implementation *pixel* parity
// would require decoding both sides to RGBA, not comparing raw files).

const std = @import("std");
const Allocator = std.mem.Allocator;

const SIGNATURE = [_]u8{ 0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a };

const CRC_TABLE: [256]u32 = buildCrcTable();

fn buildCrcTable() [256]u32 {
    @setEvalBranchQuota(4096);
    var table: [256]u32 = undefined;
    for (0..256) |n| {
        var c: u32 = @intCast(n);
        for (0..8) |_| {
            c = if (c & 1 != 0) 0xedb88320 ^ (c >> 1) else c >> 1;
        }
        table[n] = c;
    }
    return table;
}

fn crc32(bytes: []const u8) u32 {
    var crc: u32 = 0xffffffff;
    for (bytes) |b| {
        crc = CRC_TABLE[(crc ^ b) & 0xff] ^ (crc >> 8);
    }
    return crc ^ 0xffffffff;
}

fn adler32(bytes: []const u8) u32 {
    const MOD_ADLER: u32 = 65521;
    var a: u32 = 1;
    var b: u32 = 0;
    for (bytes) |byte| {
        a = (a + byte) % MOD_ADLER;
        b = (b + a) % MOD_ADLER;
    }
    return (b << 16) | a;
}

fn writeU32BE(buf: []u8, v: u32) void {
    buf[0] = @truncate(v >> 24);
    buf[1] = @truncate(v >> 16);
    buf[2] = @truncate(v >> 8);
    buf[3] = @truncate(v);
}

fn writeChunk(allocator: Allocator, out: *std.ArrayList(u8), chunk_type: *const [4]u8, body: []const u8) !void {
    var len_buf: [4]u8 = undefined;
    writeU32BE(&len_buf, @intCast(body.len));
    try out.appendSlice(allocator, &len_buf);

    const start = out.items.len;
    try out.appendSlice(allocator, chunk_type);
    try out.appendSlice(allocator, body);

    var crc_buf: [4]u8 = undefined;
    writeU32BE(&crc_buf, crc32(out.items[start..]));
    try out.appendSlice(allocator, &crc_buf);
}

/// zlib-wrap `raw` using DEFLATE "stored" (uncompressed) blocks. Always
/// emits at least one block, even for empty input.
fn zlibStore(allocator: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    // CMF=0x78 (deflate, 32K window), FLG=0x01 (fastest, FCHECK makes
    // (0x78 << 8 | FLG) a multiple of 31; no preset dictionary).
    try out.appendSlice(allocator, &[_]u8{ 0x78, 0x01 });

    var offset: usize = 0;
    while (true) {
        const remaining = raw.len - offset;
        const chunk_len: usize = @min(remaining, 65535);
        const is_final = offset + chunk_len >= raw.len;

        try out.append(allocator, if (is_final) 1 else 0);
        const len_u16: u16 = @intCast(chunk_len);
        const nlen: u16 = ~len_u16;
        try out.appendSlice(allocator, &[_]u8{
            @truncate(len_u16),       @truncate(len_u16 >> 8),
            @truncate(nlen),          @truncate(nlen >> 8),
        });
        try out.appendSlice(allocator, raw[offset .. offset + chunk_len]);

        offset += chunk_len;
        if (is_final) break;
    }

    var adler_buf: [4]u8 = undefined;
    writeU32BE(&adler_buf, adler32(raw));
    try out.appendSlice(allocator, &adler_buf);

    return out.toOwnedSlice(allocator);
}

/// Inverse of `zlibStore`, for round-trip testing: reads back a
/// stored-block-only zlib stream (as produced by this file) and verifies
/// the Adler-32 trailer. Not a general-purpose inflate — it errors on any
/// stream containing a compressed (non-stored) block.
pub fn inflateStored(allocator: Allocator, zlib_bytes: []const u8) ![]u8 {
    if (zlib_bytes.len < 6) return error.InvalidZlibStream;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var pos: usize = 2; // skip CMF/FLG
    while (true) {
        if (pos + 5 > zlib_bytes.len - 4) return error.InvalidZlibStream;
        const bfinal = zlib_bytes[pos] & 1;
        const btype = (zlib_bytes[pos] >> 1) & 0x3;
        if (btype != 0) return error.UnsupportedBlockType;
        pos += 1;
        const len: u16 = @as(u16, zlib_bytes[pos]) | (@as(u16, zlib_bytes[pos + 1]) << 8);
        const nlen: u16 = @as(u16, zlib_bytes[pos + 2]) | (@as(u16, zlib_bytes[pos + 3]) << 8);
        if (len != ~nlen) return error.InvalidStoredBlock;
        pos += 4;
        try out.appendSlice(allocator, zlib_bytes[pos .. pos + len]);
        pos += len;
        if (bfinal != 0) break;
    }

    const trailer = zlib_bytes[zlib_bytes.len - 4 ..];
    const expected = (@as(u32, trailer[0]) << 24) | (@as(u32, trailer[1]) << 16) | (@as(u32, trailer[2]) << 8) | trailer[3];
    if (adler32(out.items) != expected) return error.Adler32Mismatch;

    return out.toOwnedSlice(allocator);
}

/// Encode an RGBA8 pixel buffer (row-major, `width * height * 4` bytes)
/// as a PNG file. Caller owns the returned bytes.
pub fn encodePng(allocator: Allocator, width: u32, height: u32, rgba: []const u8) ![]u8 {
    std.debug.assert(rgba.len == @as(usize, width) * @as(usize, height) * 4);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, &SIGNATURE);

    var ihdr: [13]u8 = undefined;
    writeU32BE(ihdr[0..4], width);
    writeU32BE(ihdr[4..8], height);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // color type: RGBA
    ihdr[10] = 0; // compression method
    ihdr[11] = 0; // filter method
    ihdr[12] = 0; // interlace method
    try writeChunk(allocator, &out, "IHDR", &ihdr);

    const stride = @as(usize, width) * 4;
    const raw = try allocator.alloc(u8, (stride + 1) * height);
    defer allocator.free(raw);
    for (0..height) |y| {
        const row_start = y * (stride + 1);
        raw[row_start] = 0; // filter type: none
        @memcpy(raw[row_start + 1 .. row_start + 1 + stride], rgba[y * stride .. (y + 1) * stride]);
    }

    const idat = try zlibStore(allocator, raw);
    defer allocator.free(idat);
    try writeChunk(allocator, &out, "IDAT", idat);
    try writeChunk(allocator, &out, "IEND", &.{});

    return out.toOwnedSlice(allocator);
}

// ── Tests ──────────────────────────────────────────────────────────

const testing = std.testing;

test "encodePng starts with the PNG signature" {
    const rgba = [_]u8{ 255, 0, 0, 255 };
    const png = try encodePng(testing.allocator, 1, 1, &rgba);
    defer testing.allocator.free(png);
    try testing.expectEqualSlices(u8, &SIGNATURE, png[0..8]);
}

test "encodePng chunk CRCs are internally consistent" {
    const rgba = [_]u8{ 0, 255, 0, 255, 0, 0, 255, 255 };
    const png = try encodePng(testing.allocator, 2, 1, &rgba);
    defer testing.allocator.free(png);

    var pos: usize = 8;
    var saw_iend = false;
    while (pos + 8 <= png.len) {
        const len = (@as(u32, png[pos]) << 24) | (@as(u32, png[pos + 1]) << 16) | (@as(u32, png[pos + 2]) << 8) | png[pos + 3];
        const chunk_type = png[pos + 4 .. pos + 8];
        const body_start = pos + 8;
        const body_end = body_start + len;
        const crc_bytes = png[body_end .. body_end + 4];
        const expected_crc = (@as(u32, crc_bytes[0]) << 24) | (@as(u32, crc_bytes[1]) << 16) | (@as(u32, crc_bytes[2]) << 8) | crc_bytes[3];
        try testing.expectEqual(expected_crc, crc32(png[pos + 4 .. body_end]));
        if (std.mem.eql(u8, chunk_type, "IEND")) saw_iend = true;
        pos = body_end + 4;
    }
    try testing.expect(saw_iend);
    try testing.expectEqual(png.len, pos);
}

test "IDAT round-trips through inflateStored back to the original scanlines" {
    const width: u32 = 3;
    const height: u32 = 2;
    var rgba: [3 * 2 * 4]u8 = undefined;
    for (&rgba, 0..) |*b, i| b.* = @truncate(i * 7);

    const png = try encodePng(testing.allocator, width, height, &rgba);
    defer testing.allocator.free(png);

    // Locate the IDAT chunk.
    var pos: usize = 8;
    var idat: []const u8 = &.{};
    while (pos + 8 <= png.len) {
        const len = (@as(u32, png[pos]) << 24) | (@as(u32, png[pos + 1]) << 16) | (@as(u32, png[pos + 2]) << 8) | png[pos + 3];
        const chunk_type = png[pos + 4 .. pos + 8];
        const body = png[pos + 8 .. pos + 8 + len];
        if (std.mem.eql(u8, chunk_type, "IDAT")) idat = body;
        pos = pos + 8 + len + 4;
    }
    try testing.expect(idat.len > 0);

    const raw = try inflateStored(testing.allocator, idat);
    defer testing.allocator.free(raw);

    const stride = width * 4;
    try testing.expectEqual((stride + 1) * height, raw.len);
    for (0..height) |y| {
        try testing.expectEqual(@as(u8, 0), raw[y * (stride + 1)]);
        try testing.expectEqualSlices(u8, rgba[y * stride .. (y + 1) * stride], raw[y * (stride + 1) + 1 .. y * (stride + 1) + 1 + stride]);
    }
}

test "encodePng handles a large single-color image across multiple stored blocks" {
    const width: u32 = 200;
    const height: u32 = 200;
    const rgba = try testing.allocator.alloc(u8, @as(usize, width) * height * 4);
    defer testing.allocator.free(rgba);
    @memset(rgba, 128);

    const png = try encodePng(testing.allocator, width, height, rgba);
    defer testing.allocator.free(png);
    try testing.expectEqualSlices(u8, &SIGNATURE, png[0..8]);
    // Raw scanline data (200*4+1)*200 = 160_200 bytes exceeds one 65535-byte
    // stored block, so this also exercises the multi-block path.
    try testing.expect(png.len > 65535);
}
