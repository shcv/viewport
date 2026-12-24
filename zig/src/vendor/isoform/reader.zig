//! The schema-blind structural cursor over tagged messages (spec §5).
//!
//! `TaggedReader` enforces everything structural validity requires: minimal
//! in-range varints, no reserved hint, nonzero strictly-ascending field IDs,
//! payloads fully inside the extent, and the `max_fields` / `max_message_size`
//! budgets. It does not interpret payload content, allocate proportionally to
//! claimed sizes before bounds checks, or recurse — schema-aware
//! interpretation (hint agreement, required fields, nested messages,
//! repetitions) is a layer above this one.

const std = @import("std");
const errors = @import("errors.zig");
const Malformed = errors.Malformed;
const Budgets = @import("budgets.zig").Budgets;
const varint = @import("varint.zig");

/// A record's wire hint (spec §4): which of the seven payload shapes a
/// record uses. Hint `7` is reserved and never constructs this type —
/// encountering it is rejected as `error.HintReserved`.
pub const WireHint = enum {
    /// 1-byte fixed payload.
    fix1,
    /// 2-byte fixed payload.
    fix2,
    /// 4-byte fixed payload.
    fix4,
    /// 8-byte fixed payload.
    fix8,
    /// Minimal-varint-prefixed length, then that many bytes.
    len_varint,
    /// `u16le`-prefixed length, then that many bytes.
    len_u16,
    /// `u32le`-prefixed length, then that many bytes.
    len_u32,

    fn fromBits(bits: u3) Malformed!WireHint {
        return switch (bits) {
            0 => .fix1,
            1 => .fix2,
            2 => .fix4,
            3 => .fix8,
            4 => .len_varint,
            5 => .len_u16,
            6 => .len_u32,
            7 => error.HintReserved,
        };
    }
};

/// One structurally-parsed record: its field ID, wire hint, and payload
/// slice (borrowed from the input buffer — reading never allocates).
pub const Field = struct {
    /// The record's field ID, in `[1, 2^29 - 1]`.
    id: u32,
    /// The record's wire hint.
    hint: WireHint,
    /// The record's payload bytes (the length prefix, if any, is not
    /// included).
    payload: []const u8,
};

/// A schema-blind cursor over a tagged message's records.
///
/// Construct with `TaggedReader.init`, then call `next` repeatedly until it
/// returns `null`, which happens only once the cursor has consumed exactly
/// the buffer's extent. Any structural violation is reported as
/// `error.Malformed` and the reader MUST NOT be used further (partial
/// results are not meaningful).
pub const TaggedReader = struct {
    buf: []const u8,
    pos: usize,
    budgets: Budgets,
    last_id: u32,
    field_count: u32,

    /// Create a reader over `buf`, whose length is the message's extent.
    ///
    /// Checks `max_message_size` up front, before any parsing.
    pub fn init(buf: []const u8, budgets: Budgets) Malformed!TaggedReader {
        if (buf.len > budgets.max_message_size) return error.BudgetSize;
        return TaggedReader{
            .buf = buf,
            .pos = 0,
            .budgets = budgets,
            .last_id = 0,
            .field_count = 0,
        };
    }

    /// Parse and return the next record, or `null` if the cursor has
    /// consumed exactly the extent.
    ///
    /// A partial record at the end of the buffer (or any other structural
    /// violation) is reported as `error.Malformed`, never as `null`: the
    /// only way to see `null` is for the parse position to land exactly on
    /// `buf.len`.
    pub fn next(self: *TaggedReader) Malformed!?Field {
        if (self.pos == self.buf.len) return null;
        if (self.field_count >= self.budgets.max_fields) return error.BudgetFields;

        const header = try varint.decodeHeader(self.buf[self.pos..]);
        const field_id = header.value >> 3;
        const hint_bits: u3 = @intCast(header.value & 0x7);

        if (field_id == 0) return error.IdZero;
        if (field_id <= self.last_id) return error.IdOrder;
        const hint = try WireHint.fromBits(hint_bits);

        const after_header = std.math.add(usize, self.pos, header.len) catch return error.Overflow;

        var payload_start: usize = undefined;
        var payload_len: usize = undefined;

        switch (hint) {
            .fix1 => {
                payload_start = after_header;
                payload_len = 1;
            },
            .fix2 => {
                payload_start = after_header;
                payload_len = 2;
            },
            .fix4 => {
                payload_start = after_header;
                payload_len = 4;
            },
            .fix8 => {
                payload_start = after_header;
                payload_len = 8;
            },
            .len_varint => {
                const len = try varint.decodeLength(self.buf[after_header..]);
                // `decodeLength` consumed `len.len` from `buf[after_header..]`,
                // so `payload_start <= buf.len`. Compare the claim against the
                // remaining extent in u64 — never add it to the position — so
                // an over-extent claim is `Truncated` on every platform width
                // (spec §4), even when the addition would overflow usize.
                payload_start = after_header + len.len;
                if (len.value > self.buf.len - payload_start) return error.Truncated;
                payload_len = @intCast(len.value);
            },
            .len_u16 => {
                const end = std.math.add(usize, after_header, 2) catch return error.Overflow;
                if (end > self.buf.len) return error.Truncated;
                payload_len = std.mem.readInt(u16, self.buf[after_header..][0..2], .little);
                payload_start = end;
            },
            .len_u32 => {
                const end = std.math.add(usize, after_header, 4) catch return error.Overflow;
                if (end > self.buf.len) return error.Truncated;
                payload_len = std.mem.readInt(u32, self.buf[after_header..][0..4], .little);
                payload_start = end;
            },
        }

        // Every branch above leaves `payload_start <= buf.len` and, for
        // len_varint, `payload_len <= buf.len - payload_start`; this remaining-
        // space comparison (spec §4) covers the rest without any addition
        // that could overflow.
        if (payload_len > self.buf.len - payload_start) return error.Truncated;
        const payload_end = payload_start + payload_len;
        const payload = self.buf[payload_start..payload_end];

        self.pos = payload_end;
        self.last_id = field_id;
        self.field_count += 1;

        return Field{ .id = field_id, .hint = hint, .payload = payload };
    }
};

const testing = std.testing;
const TaggedWriter = @import("writer.zig").TaggedWriter;

// ---- empty buffer ---------------------------------------------------------

test "empty buffer yields null immediately" {
    var r = try TaggedReader.init(&[_]u8{}, .{});
    try testing.expectEqual(@as(?Field, null), try r.next());
}

test "null is idempotent once extent is consumed" {
    var r = try TaggedReader.init(&[_]u8{}, .{});
    try testing.expectEqual(@as(?Field, null), try r.next());
    try testing.expectEqual(@as(?Field, null), try r.next());
    try testing.expectEqual(@as(?Field, null), try r.next());
}

test "null is idempotent after a nonempty message is fully consumed" {
    var w = TaggedWriter.init(testing.allocator);
    defer w.deinit();
    try w.fieldFixed(1, &[_]u8{0xAB});
    const bytes = try w.finish();
    defer testing.allocator.free(bytes);

    var r = try TaggedReader.init(bytes, .{});
    try testing.expect((try r.next()) != null);
    try testing.expectEqual(@as(?Field, null), try r.next());
    try testing.expectEqual(@as(?Field, null), try r.next());
}

// ---- max_fields boundary ---------------------------------------------------

fn buildNFix1Fields(n: u32) ![]u8 {
    var w = TaggedWriter.init(testing.allocator);
    defer w.deinit();
    var id: u32 = 1;
    while (id <= n) : (id += 1) {
        try w.fieldFixed(id, &[_]u8{@truncate(id)});
    }
    return w.finish();
}

test "max_fields exactly matching record count is accepted" {
    const bytes = try buildNFix1Fields(6);
    defer testing.allocator.free(bytes);
    var r = try TaggedReader.init(bytes, .{ .max_fields = 6 });
    var count: usize = 0;
    while (try r.next()) |_| count += 1;
    try testing.expectEqual(@as(usize, 6), count);
}

test "max_fields one below record count rejects on the field that exceeds it" {
    const bytes = try buildNFix1Fields(6);
    defer testing.allocator.free(bytes);
    var r = try TaggedReader.init(bytes, .{ .max_fields = 5 });
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        try testing.expect((try r.next()) != null);
    }
    try testing.expectError(error.BudgetFields, r.next());
}

// ---- max_message_size boundary --------------------------------------------

test "max_message_size exact extent is accepted" {
    const bytes = try buildNFix1Fields(3);
    defer testing.allocator.free(bytes);
    _ = try TaggedReader.init(bytes, .{ .max_message_size = bytes.len });
}

test "max_message_size one below extent is rejected" {
    const bytes = try buildNFix1Fields(3);
    defer testing.allocator.free(bytes);
    try testing.expectError(error.BudgetSize, TaggedReader.init(bytes, .{ .max_message_size = bytes.len - 1 }));
}

// ---- LEN_U32 declared-length boundary values ---------------------------------

test "len_4 declaring u32 max with short buffer is truncated not a panic" {
    // header: id=1, hint=LEN_U32 (bits 110=6) -> (1<<3)|6 = 0x0E.
    // length prefix: u32::MAX little-endian.
    // then only 2 trailing bytes, far short of the claimed 4-GiB-ish payload.
    var bytes = std.ArrayList(u8).empty;
    defer bytes.deinit(testing.allocator);
    try bytes.append(testing.allocator, 0x0E);
    try bytes.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToLittle(u32, std.math.maxInt(u32))));
    try bytes.appendSlice(testing.allocator, &[_]u8{ 0x11, 0x22 });

    var r = try TaggedReader.init(bytes.items, .{});
    try testing.expectError(error.Truncated, r.next());
}

test "len_4 declaring length that exactly exceeds remaining buffer by one is truncated" {
    // Payload actually present: 3 bytes. Declared length: 4 (one too many).
    var bytes = std.ArrayList(u8).empty;
    defer bytes.deinit(testing.allocator);
    try bytes.append(testing.allocator, 0x0E);
    try bytes.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToLittle(u32, 4)));
    try bytes.appendSlice(testing.allocator, &[_]u8{ 0xAA, 0xBB, 0xCC });

    var r = try TaggedReader.init(bytes.items, .{});
    try testing.expectError(error.Truncated, r.next());
}

test "len_4 declaring length that exactly matches remaining buffer is accepted" {
    var bytes = std.ArrayList(u8).empty;
    defer bytes.deinit(testing.allocator);
    try bytes.append(testing.allocator, 0x0E);
    try bytes.appendSlice(testing.allocator, &std.mem.toBytes(std.mem.nativeToLittle(u32, 3)));
    try bytes.appendSlice(testing.allocator, &[_]u8{ 0xAA, 0xBB, 0xCC });

    var r = try TaggedReader.init(bytes.items, .{});
    const field = (try r.next()).?;
    try testing.expectEqualSlices(u8, &[_]u8{ 0xAA, 0xBB, 0xCC }, field.payload);
    try testing.expectEqual(@as(?Field, null), try r.next());
}
