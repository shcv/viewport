//! LEB128 varints (spec §3).
//!
//! Isoform varints are LEB128: value bits in groups of 7, least-significant
//! group first, continuation flag (bit 7) set on every byte except the
//! last. Two roles use the same encoding with different limits:
//!
//! | Role | Value range | Max width | Final-byte cap |
//! |---|---|---|---|
//! | Field header | `< 2^32` | 5 bytes | 5th byte ≤ `0x0F` |
//! | `LEN_VARINT` length | `< 2^64` | 10 bytes | 10th byte = `0x01` |
//!
//! Minimality is mandatory: the final byte MUST NOT be `0x00` unless the
//! whole varint is the single byte `0x00`. Decoders reject non-minimal
//! varints (`VarintNonMinimal`) and out-of-range or over-width varints
//! (`VarintRange`); a varint that runs past the available bytes is
//! `Truncated`.

const std = @import("std");
const errors = @import("errors.zig");
const Malformed = errors.Malformed;

const CONTINUATION: u8 = 0x80;
const PAYLOAD_MASK: u8 = 0x7F;

/// A decoded varint: the value and the number of bytes it occupied.
pub const Decoded = struct { value: u64, len: usize };

/// A decoded field-header varint: the value and the number of bytes it
/// occupied.
pub const DecodedHeader = struct { value: u32, len: usize };

const Role = enum { header, length };

fn maxBytes(role: Role) usize {
    return switch (role) {
        .header => 5,
        .length => 10,
    };
}

/// Whether `payload` is an acceptable final-byte value for `role`, given the
/// total number of bytes (`byte_count`) the varint occupied.
fn finalByteOk(role: Role, payload: u8, byte_count: usize) bool {
    return switch (role) {
        .header => byte_count != 5 or payload <= 0x0F,
        .length => byte_count != 10 or payload == 0x01,
    };
}

/// Shared LEB128 decode core. `role` bounds the width and final-byte cap.
fn decode(buf: []const u8, role: Role) Malformed!Decoded {
    var value: u64 = 0;
    var i: usize = 0;
    const max_bytes = maxBytes(role);
    while (i < max_bytes) : (i += 1) {
        if (i >= buf.len) return error.Truncated;
        const byte = buf[i];
        const payload = byte & PAYLOAD_MASK;
        const byte_count = i + 1;
        // `i` is bounded by `max_bytes <= 10`, so `i * 7 <= 63`: this shift
        // never exceeds u64's width.
        value |= @as(u64, payload) << @intCast(i * 7);
        if (byte & CONTINUATION == 0) {
            if (byte_count > 1 and payload == 0) return error.VarintNonMinimal;
            if (!finalByteOk(role, payload, byte_count)) return error.VarintRange;
            return Decoded{ .value = value, .len = byte_count };
        }
    }
    // Ran through `max_bytes` bytes without terminating: the value (or its
    // encoding) exceeds the role's range.
    return error.VarintRange;
}

/// Decode a field-header varint (`value < 2^32`, at most 5 bytes, 5th
/// byte's payload `<= 0x0F`).
pub fn decodeHeader(buf: []const u8) Malformed!DecodedHeader {
    const d = try decode(buf, .header);
    // The final-byte cap above already guarantees `value < 2^32` whenever a
    // full 5-byte varint was read; for shorter varints it holds trivially
    // (at most 4 * 7 = 28 value bits). `math.cast` is a defensive backstop.
    const value = std.math.cast(u32, d.value) orelse return error.VarintRange;
    return DecodedHeader{ .value = value, .len = d.len };
}

/// Decode a `LEN_VARINT`-length varint (`value < 2^64`, at most 10 bytes, 10th
/// byte's payload `== 0x01`).
pub fn decodeLength(buf: []const u8) Malformed!Decoded {
    return decode(buf, .length);
}

/// Append `value` to `list` as a minimal LEB128 varint.
///
/// This is the single encoding routine for both varint roles: since it
/// always emits the fewest bytes needed, the role-specific range and
/// final-byte-cap rules are automatically satisfied for any value the
/// caller has already validated as in-range for that role.
pub fn encode(list: *std.ArrayList(u8), allocator: std.mem.Allocator, value_in: u64) !void {
    var value = value_in;
    while (true) {
        const byte: u8 = @truncate(value & PAYLOAD_MASK);
        value >>= 7;
        if (value == 0) {
            try list.append(allocator, byte);
            return;
        }
        try list.append(allocator, byte | CONTINUATION);
    }
}

/// Encode `value_in` as a minimal LEB128 varint into a stack buffer and return the written slice.
pub fn encodeBuf(value_in: u64, buf: *[10]u8) []const u8 {
    var value = value_in;
    var i: usize = 0;
    while (true) {
        const byte: u8 = @truncate(value & PAYLOAD_MASK);
        value >>= 7;
        if (value == 0) {
            buf[i] = byte;
            return buf[0 .. i + 1];
        }
        buf[i] = byte | CONTINUATION;
        i += 1;
    }
}

/// Byte length of the minimal LEB128 encoding of `value_in`.
pub fn encodedLen(value_in: u64) u64 {
    var value = value_in;
    var len: u64 = 1;
    while (value >= 128) : (value >>= 7) len += 1;
    return len;
}

/// Whether `value` fits in an unsigned little-endian integer of `width` bytes (`width` in {1, 2, 4, 8}).
pub fn fitsWidth(value: u64, width: u8) bool {
    return switch (width) {
        1 => value <= std.math.maxInt(u8),
        2 => value <= std.math.maxInt(u16),
        4 => value <= std.math.maxInt(u32),
        8 => true,
        else => false,
    };
}

/// Reversible ZigZag bijection on a `width`-byte unsigned word (`width` in {2, 4, 8}).
pub fn zigzagEncode(word: u64, width: u8) u64 {
    const mask: u64 = switch (width) {
        2 => std.math.maxInt(u16),
        4 => std.math.maxInt(u32),
        8 => std.math.maxInt(u64),
        else => unreachable,
    };
    const shift: u6 = switch (width) {
        2 => 15,
        4 => 31,
        8 => 63,
        else => unreachable,
    };
    const w = word & mask;
    const sign: u64 = if ((w >> shift) != 0) mask else 0;
    return ((w << 1) & mask) ^ sign;
}

/// Inverse of `zigzagEncode` on a `width`-byte unsigned word (`width` in {2, 4, 8}).
pub fn zigzagDecode(z: u64, width: u8) u64 {
    const mask: u64 = switch (width) {
        2 => std.math.maxInt(u16),
        4 => std.math.maxInt(u32),
        8 => std.math.maxInt(u64),
        else => unreachable,
    };
    const sign: u64 = if ((z & 1) != 0) mask else 0;
    return ((z >> 1) ^ sign) & mask;
}

const testing = std.testing;

// ---- header role: 4-vs-5-byte boundary -------------------------------

test "header four byte max value accepted" {
    // 2^28 - 1: the largest value four 7-bit groups can hold (28 bits, all
    // set). No 5th byte, so the role's final-byte cap doesn't apply.
    const buf = [_]u8{ 0xFF, 0xFF, 0xFF, 0x7F };
    const d = try decodeHeader(&buf);
    try testing.expectEqual(@as(u32, 0x0FFF_FFFF), d.value);
    try testing.expectEqual(@as(usize, 4), d.len);
}

test "header five byte first value accepted" {
    // 2^28: one past the 4-byte ceiling, the first value requiring a 5th
    // byte. Final byte payload is 0x01, well under the 0x0F cap.
    const buf = [_]u8{ 0x80, 0x80, 0x80, 0x80, 0x01 };
    const d = try decodeHeader(&buf);
    try testing.expectEqual(@as(u32, 0x1000_0000), d.value);
    try testing.expectEqual(@as(usize, 5), d.len);
}

// ---- header role: 5th-byte cap 0x0F -----------------------------------

test "header fifth byte cap accepted at boundary" {
    // u32::MAX: the 5th byte's payload is exactly 0x0F, the role's cap.
    const buf = [_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0x0F };
    const d = try decodeHeader(&buf);
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), d.value);
    try testing.expectEqual(@as(usize, 5), d.len);
}

test "header fifth byte cap rejected one past boundary" {
    // Same shape, but the 5th byte's payload is 0x10 (one past the cap):
    // the represented value (2^32) no longer fits a u32, so this is
    // VarintRange, not merely "big but representable".
    const buf = [_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0x10 };
    try testing.expectError(error.VarintRange, decodeHeader(&buf));
}

// ---- LEN_VARINT role: 10th-byte cap 0x01 -----------------------------------

test "length tenth byte cap accepted at boundary" {
    // u64::MAX needs exactly 10 groups (9 * 7 = 63 bits, all-ones, plus one
    // leftover bit in the 10th group), so the 10th byte's payload is 0x01 —
    // the only value the role's cap permits.
    var buf = [_]u8{0xFF} ** 10;
    buf[9] = 0x01;
    const d = try decodeLength(&buf);
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), d.value);
    try testing.expectEqual(@as(usize, 10), d.len);
}

test "length tenth byte cap rejected when not 0x01" {
    var buf = [_]u8{0xFF} ** 10;
    buf[9] = 0x02;
    try testing.expectError(error.VarintRange, decodeLength(&buf));
}

test "length eleventh byte rejected even if present" {
    // 10 continuation-flagged bytes followed by an 11th byte: the role's
    // max width (10 bytes) is exceeded before the 11th byte is even
    // considered.
    var buf = [_]u8{0xFF} ** 11;
    buf[10] = 0x01;
    try testing.expectError(error.VarintRange, decodeLength(&buf));
}

// ---- minimality (decode-side rejection) --------------------------------

test "header non minimal two byte encoding of small value rejected" {
    // Value 10 fits in one byte (0x0A); this is the non-minimal 2-byte form
    // with a trailing 0x00.
    const buf = [_]u8{ 0x8A, 0x00 };
    try testing.expectError(error.VarintNonMinimal, decodeHeader(&buf));
}

test "length non minimal two byte encoding rejected" {
    const buf = [_]u8{ 0x85, 0x00 };
    try testing.expectError(error.VarintNonMinimal, decodeLength(&buf));
}

test "single zero byte is minimal and accepted" {
    // The single byte 0x00 is the sole exception to "final byte MUST NOT be
    // 0x00": it's the minimal (and only) encoding of value 0.
    const buf = [_]u8{0x00};
    const dh = try decodeHeader(&buf);
    try testing.expectEqual(@as(u32, 0), dh.value);
    try testing.expectEqual(@as(usize, 1), dh.len);

    const dl = try decodeLength(&buf);
    try testing.expectEqual(@as(u64, 0), dl.value);
    try testing.expectEqual(@as(usize, 1), dl.len);
}

// ---- truncation ---------------------------------------------------------

test "header truncated mid varint" {
    const buf = [_]u8{0x80};
    try testing.expectError(error.Truncated, decodeHeader(&buf));
}

test "length truncated mid varint" {
    const buf = [_]u8{ 0x80, 0x80 };
    try testing.expectError(error.Truncated, decodeLength(&buf));
}

test "header truncated on completely empty buffer" {
    try testing.expectError(error.Truncated, decodeHeader(&[_]u8{}));
}

// ---- encode minimality at boundary values -------------------------------

test "encode zero is single byte" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    try encode(&list, testing.allocator, 0);
    try testing.expectEqualSlices(u8, &[_]u8{0x00}, list.items);
}

test "encode 127 is single byte" {
    // 127 = 0b1111111: the largest one-byte value.
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    try encode(&list, testing.allocator, 127);
    try testing.expectEqualSlices(u8, &[_]u8{0x7F}, list.items);
}

test "encode 128 is two bytes" {
    // 128 = 2^7: the smallest value needing a second byte.
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    try encode(&list, testing.allocator, 128);
    try testing.expectEqualSlices(u8, &[_]u8{ 0x80, 0x01 }, list.items);
}

test "encode u32 max is five bytes matching header cap" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    try encode(&list, testing.allocator, @as(u64, std.math.maxInt(u32)));
    try testing.expectEqualSlices(u8, &[_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0x0F }, list.items);
    // And decodes back exactly via the header role.
    const d = try decodeHeader(list.items);
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), d.value);
    try testing.expectEqual(@as(usize, 5), d.len);
}

test "encode u64 max is ten bytes matching length cap" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    try encode(&list, testing.allocator, std.math.maxInt(u64));
    var expected = [_]u8{0xFF} ** 10;
    expected[9] = 0x01;
    try testing.expectEqualSlices(u8, &expected, list.items);
    // And decodes back exactly via the length role (out of range for the
    // header role, which is u32-bounded).
    const d = try decodeLength(list.items);
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), d.value);
    try testing.expectEqual(@as(usize, 10), d.len);
}

test "encode decode round trip at every boundary value" {
    // Values that sit exactly on a byte-width boundary in either role.
    const boundary_values = [_]u64{
        0,
        127,
        128,
        0x0FFF_FFFF,
        0x1000_0000,
        std.math.maxInt(u32),
        @as(u64, std.math.maxInt(u32)) + 1,
        std.math.maxInt(u64),
    };
    for (boundary_values) |v| {
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(testing.allocator);
        try encode(&list, testing.allocator, v);
        const d = try decodeLength(list.items);
        try testing.expectEqual(v, d.value);
        try testing.expectEqual(list.items.len, d.len);
    }
}
