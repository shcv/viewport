//! The canonical tagged-message writer (spec §8).
//!
//! `TaggedWriter` makes non-canonical output unrepresentable: field IDs must
//! be supplied in strictly ascending order, varints are always emitted
//! minimally, and length-prefix widths are chosen explicitly by the caller
//! (mirroring the schema, which is what fixes them for a real encoder built
//! on top of this layer). There is no way to write a record out of order, a
//! non-minimal varint, or a mismatched length prefix.
//!
//! `TaggedWriter` owns an internal `std.ArrayList(u8)` built against a
//! caller-supplied allocator (given at `init`); `finish` hands back the
//! accumulated bytes as an owned slice (free with the same allocator), or
//! `deinit` discards them.

const std = @import("std");
const errors = @import("errors.zig");
const EncodeErr = errors.EncodeErr;
const varint = @import("varint.zig");

const MAX_FIELD_ID: u32 = (1 << 29) - 1;

const HintBits = enum(u3) {
    fix1 = 0,
    fix2 = 1,
    fix4 = 2,
    fix8 = 3,
    len_varint = 4,
    len_u16 = 5,
    len_u32 = 6,
};

/// Which length-prefix width a blob field uses.
pub const LengthEncoding = enum {
    /// Minimal-varint-prefixed length (`LEN_VARINT`).
    varint,
    /// `u16le`-prefixed length (`LEN_U16`).
    u16,
    /// `u32le`-prefixed length (`LEN_U32`).
    u32,
};

/// Element size-prefix encoding inside a length-prefixed blob/message list.
pub const ListItemPrefix = enum {
    /// 1-byte little-endian element size prefix (`element_width = 1`, unpacked).
    fixed1,
    /// 2-byte little-endian element size prefix (`element_width = 2`, unpacked).
    fixed2,
    /// 4-byte little-endian element size prefix (`element_width = 4`, unpacked).
    fixed4,
    /// 8-byte little-endian element size prefix (`element_width = 8`, unpacked).
    fixed8,
    /// Minimal LEB128 varint element size prefix (`element_packing = varint`).
    varint,
};

const FrameKind = enum { message, list, list_item };

const WriterFrame = struct {
    kind: FrameKind,
    hint: LengthEncoding = .varint,
    item_prefix: ListItemPrefix = .varint,
    prefix_pos: usize,
    body_start: usize,
    last_id: u32 = 0,
};

/// A canonical tagged-message builder.
///
/// Fields must be written in strictly ascending, nonzero ID order;
/// violating this (or any other canonicalization rule the writer can
/// detect) returns `EncodeErr` rather than producing malformed output.
///
/// Nested messages may be written in place with `beginBlob` and `endBlob`,
/// optimistically reserving 1 byte for `LengthEncoding.varint`.
pub const TaggedWriter = struct {
    list: std.ArrayList(u8),
    frames: std.ArrayList(WriterFrame),
    allocator: std.mem.Allocator,
    last_id: u32,

    /// Create an empty writer backed by `allocator`.
    pub fn init(allocator: std.mem.Allocator) TaggedWriter {
        return TaggedWriter{
            .list = .empty,
            .frames = .empty,
            .allocator = allocator,
            .last_id = 0,
        };
    }

    /// Discard the writer and any bytes accumulated so far.
    pub fn deinit(self: *TaggedWriter) void {
        self.frames.deinit(self.allocator);
        self.list.deinit(self.allocator);
    }

    /// Write a fixed-width field. `bytes.len` MUST be one of `{1, 2, 4, 8}`;
    /// the wire hint is derived from it.
    pub fn fieldFixed(self: *TaggedWriter, id: u32, bytes: []const u8) !void {
        const hint: HintBits = switch (bytes.len) {
            1 => .fix1,
            2 => .fix2,
            4 => .fix4,
            8 => .fix8,
            else => return error.BadFixedWidth,
        };
        try self.writeHeader(id, hint);
        try self.list.appendSlice(self.allocator, bytes);
    }

    /// Write a length-prefixed blob field. `bytes.len` MUST fit in the
    /// chosen prefix width (always true for `LengthEncoding.varint`, since it covers the
    /// full `u64` range).
    pub fn fieldBlob(self: *TaggedWriter, id: u32, hint: LengthEncoding, bytes: []const u8) !void {
        const len: u64 = bytes.len;
        const hint_bits: HintBits = switch (hint) {
            .varint => .len_varint,
            .u16 => blk: {
                if (len > std.math.maxInt(u16)) return error.LengthTooLarge;
                break :blk .len_u16;
            },
            .u32 => blk: {
                if (len > std.math.maxInt(u32)) return error.LengthTooLarge;
                break :blk .len_u32;
            },
        };
        try self.writeHeader(id, hint_bits);
        switch (hint) {
            .varint => try varint.encode(&self.list, self.allocator, len),
            .u16 => {
                var buf: [2]u8 = undefined;
                std.mem.writeInt(u16, &buf, @intCast(len), .little);
                try self.list.appendSlice(self.allocator, &buf);
            },
            .u32 => {
                var buf: [4]u8 = undefined;
                std.mem.writeInt(u32, &buf, @intCast(len), .little);
                try self.list.appendSlice(self.allocator, &buf);
            },
        }
        try self.list.appendSlice(self.allocator, bytes);
    }

    /// Begin writing a nested tagged message in place.
    /// For `LengthEncoding.varint`, reserves 1 byte optimistically; closing a
    /// payload of `<= 127` bytes patches the length in place without shifting.
    pub fn beginBlob(self: *TaggedWriter, id: u32, hint: LengthEncoding) !void {
        try self.openLengthField(id, hint, .message);
    }

    /// Close the innermost frame opened by `beginBlob` and patch its length prefix.
    pub fn endBlob(self: *TaggedWriter) !void {
        if (self.frames.items.len == 0) return error.UnbalancedNesting;
        const frame = self.frames.items[self.frames.items.len - 1];
        if (frame.kind != .message) return error.UnbalancedNesting;
        try self.patchLength(frame.prefix_pos, frame.body_start, frame.hint);
        _ = self.frames.pop();
    }

    /// Begin writing a repetition (list) field in place.
    /// Inside a list frame, only `beginItem`/`endItem`, `itemBlob`, `itemFixed`,
    /// `itemVarint`, `itemZigzag`, and `endList` are permitted.
    pub fn beginList(self: *TaggedWriter, id: u32, hint: LengthEncoding) !void {
        try self.openLengthField(id, hint, .list);
    }

    /// Close the innermost frame opened by `beginList` and patch its outer length prefix.
    pub fn endList(self: *TaggedWriter) !void {
        if (self.frames.items.len == 0) return error.UnbalancedNesting;
        const frame = self.frames.items[self.frames.items.len - 1];
        if (frame.kind != .list) return error.UnbalancedNesting;
        try self.patchLength(frame.prefix_pos, frame.body_start, frame.hint);
        _ = self.frames.pop();
    }

    /// Begin writing a nested-message item inside the innermost list frame.
    /// For `ListItemPrefix.varint`, reserves 1 byte optimistically.
    pub fn beginItem(self: *TaggedWriter, prefix: ListItemPrefix) !void {
        try self.requireListFrame();
        const reserve: usize = switch (prefix) {
            .fixed1, .varint => 1,
            .fixed2 => 2,
            .fixed4 => 4,
            .fixed8 => 8,
        };
        const prefix_pos = self.list.items.len;
        try self.list.appendNTimes(self.allocator, 0, reserve);
        try self.frames.append(self.allocator, .{
            .kind = .list_item,
            .item_prefix = prefix,
            .prefix_pos = prefix_pos,
            .body_start = prefix_pos + reserve,
            .last_id = 0,
        });
    }

    /// Close the innermost frame opened by `beginItem` and patch its item size prefix.
    pub fn endItem(self: *TaggedWriter) !void {
        if (self.frames.items.len == 0) return error.UnbalancedNesting;
        const frame = self.frames.items[self.frames.items.len - 1];
        if (frame.kind != .list_item) return error.UnbalancedNesting;
        try self.patchItemPrefix(frame.prefix_pos, frame.body_start, frame.item_prefix);
        _ = self.frames.pop();
    }

    /// Append one length-prefixed blob item to the innermost list frame.
    pub fn itemBlob(self: *TaggedWriter, prefix: ListItemPrefix, bytes: []const u8) !void {
        try self.requireListFrame();
        const len: u64 = bytes.len;
        switch (prefix) {
            .fixed1 => {
                if (len > std.math.maxInt(u8)) return error.LengthTooLarge;
                try self.list.append(self.allocator, @intCast(len));
            },
            .fixed2 => {
                if (len > std.math.maxInt(u16)) return error.LengthTooLarge;
                var buf: [2]u8 = undefined;
                std.mem.writeInt(u16, &buf, @intCast(len), .little);
                try self.list.appendSlice(self.allocator, &buf);
            },
            .fixed4 => {
                if (len > std.math.maxInt(u32)) return error.LengthTooLarge;
                var buf: [4]u8 = undefined;
                std.mem.writeInt(u32, &buf, @intCast(len), .little);
                try self.list.appendSlice(self.allocator, &buf);
            },
            .fixed8 => {
                var buf: [8]u8 = undefined;
                std.mem.writeInt(u64, &buf, len, .little);
                try self.list.appendSlice(self.allocator, &buf);
            },
            .varint => try varint.encode(&self.list, self.allocator, len),
        }
        try self.list.appendSlice(self.allocator, bytes);
    }

    /// Append one unpacked fixed-width element to the innermost list frame.
    pub fn itemFixed(self: *TaggedWriter, bytes: []const u8) !void {
        try self.requireListFrame();
        switch (bytes.len) {
            1, 2, 4, 8 => {},
            else => return error.BadFixedWidth,
        }
        try self.list.appendSlice(self.allocator, bytes);
    }

    /// Append one varint-packed unsigned word element (`width` in {2, 4, 8}) to the innermost list frame.
    pub fn itemVarint(self: *TaggedWriter, width: u8, value: u64) !void {
        try self.requireListFrame();
        if (width != 2 and width != 4 and width != 8) return error.BadFixedWidth;
        if (!varint.fitsWidth(value, width)) return error.LengthTooLarge;
        try varint.encode(&self.list, self.allocator, value);
    }

    /// Append one zigzag-packed word element (`width` in {2, 4, 8}) to the innermost list frame.
    pub fn itemZigzag(self: *TaggedWriter, width: u8, word: u64) !void {
        try self.requireListFrame();
        if (width != 2 and width != 4 and width != 8) return error.BadFixedWidth;
        if (!varint.fitsWidth(word, width)) return error.LengthTooLarge;
        try varint.encode(&self.list, self.allocator, varint.zigzagEncode(word, width));
    }

    /// Finish building and return the encoded bytes. The caller owns the
    /// returned slice and must free it with the allocator passed to `init`.
    /// The writer is emptied and may be reused (or dropped) afterward.
    pub fn finish(self: *TaggedWriter) ![]u8 {
        if (self.frames.items.len != 0) return error.UnbalancedNesting;
        self.last_id = 0;
        return self.list.toOwnedSlice(self.allocator);
    }

    fn requireListFrame(self: *const TaggedWriter) !void {
        if (self.frames.items.len == 0 or self.frames.items[self.frames.items.len - 1].kind != .list) {
            return error.UnbalancedNesting;
        }
    }

    fn openLengthField(self: *TaggedWriter, id: u32, hint: LengthEncoding, kind: FrameKind) !void {
        const hint_bits: HintBits = switch (hint) {
            .varint => .len_varint,
            .u16 => .len_u16,
            .u32 => .len_u32,
        };
        const reserve: usize = switch (hint) {
            .varint => 1,
            .u16 => 2,
            .u32 => 4,
        };
        try self.writeHeader(id, hint_bits);
        const prefix_pos = self.list.items.len;
        try self.list.appendNTimes(self.allocator, 0, reserve);
        try self.frames.append(self.allocator, .{
            .kind = kind,
            .hint = hint,
            .prefix_pos = prefix_pos,
            .body_start = prefix_pos + reserve,
            .last_id = 0,
        });
    }

    fn patchVarint(self: *TaggedWriter, prefix_pos: usize, body_start: usize, body_len: usize) !void {
        var buf: [10]u8 = undefined;
        const encoded = varint.encodeBuf(body_len, &buf);
        if (encoded.len > 1) {
            const delta = encoded.len - 1;
            const old_end = self.list.items.len;
            try self.list.resize(self.allocator, old_end + delta);
            std.mem.copyBackwards(
                u8,
                self.list.items[body_start + delta .. old_end + delta],
                self.list.items[body_start..old_end],
            );
        }
        @memcpy(self.list.items[prefix_pos .. prefix_pos + encoded.len], encoded);
    }

    fn patchLength(self: *TaggedWriter, prefix_pos: usize, body_start: usize, hint: LengthEncoding) !void {
        const body_len = self.list.items.len - body_start;
        switch (hint) {
            .varint => try self.patchVarint(prefix_pos, body_start, body_len),
            .u16 => {
                if (body_len > std.math.maxInt(u16)) return error.LengthTooLarge;
                var buf: [2]u8 = undefined;
                std.mem.writeInt(u16, &buf, @intCast(body_len), .little);
                @memcpy(self.list.items[prefix_pos .. prefix_pos + 2], &buf);
            },
            .u32 => {
                if (body_len > std.math.maxInt(u32)) return error.LengthTooLarge;
                var buf: [4]u8 = undefined;
                std.mem.writeInt(u32, &buf, @intCast(body_len), .little);
                @memcpy(self.list.items[prefix_pos .. prefix_pos + 4], &buf);
            },
        }
    }

    fn patchItemPrefix(self: *TaggedWriter, prefix_pos: usize, body_start: usize, prefix: ListItemPrefix) !void {
        const body_len = self.list.items.len - body_start;
        switch (prefix) {
            .varint => try self.patchVarint(prefix_pos, body_start, body_len),
            .fixed1 => {
                if (body_len > std.math.maxInt(u8)) return error.LengthTooLarge;
                self.list.items[prefix_pos] = @intCast(body_len);
            },
            .fixed2 => {
                if (body_len > std.math.maxInt(u16)) return error.LengthTooLarge;
                var buf: [2]u8 = undefined;
                std.mem.writeInt(u16, &buf, @intCast(body_len), .little);
                @memcpy(self.list.items[prefix_pos .. prefix_pos + 2], &buf);
            },
            .fixed4 => {
                if (body_len > std.math.maxInt(u32)) return error.LengthTooLarge;
                var buf: [4]u8 = undefined;
                std.mem.writeInt(u32, &buf, @intCast(body_len), .little);
                @memcpy(self.list.items[prefix_pos .. prefix_pos + 4], &buf);
            },
            .fixed8 => {
                var buf: [8]u8 = undefined;
                std.mem.writeInt(u64, &buf, body_len, .little);
                @memcpy(self.list.items[prefix_pos .. prefix_pos + 8], &buf);
            },
        }
    }

    fn writeHeader(self: *TaggedWriter, id: u32, hint: HintBits) !void {
        if (self.frames.items.len > 0 and self.frames.items[self.frames.items.len - 1].kind == .list) {
            return error.UnbalancedNesting;
        }
        if (id == 0 or id > MAX_FIELD_ID) return error.IdOutOfRange;
        const prev = if (self.frames.items.len > 0)
            self.frames.items[self.frames.items.len - 1].last_id
        else
            self.last_id;
        if (id <= prev) return error.IdNotAscending;
        // `id <= MAX_FIELD_ID` (2^29 - 1), so `id << 3` fits in u32 with
        // room for the 3 hint bits: no overflow.
        const header_val: u32 = (id << 3) | @as(u32, @intFromEnum(hint));
        try varint.encode(&self.list, self.allocator, header_val);
        if (self.frames.items.len > 0) {
            self.frames.items[self.frames.items.len - 1].last_id = id;
        } else {
            self.last_id = id;
        }
    }
};

const testing = std.testing;

const MAX_FIELD_ID_TEST: u32 = (1 << 29) - 1; // 536_870_911

// ---- field ID ordering ---------------------------------------------------

test "descending id rejected" {
    var w = TaggedWriter.init(testing.allocator);
    defer w.deinit();
    try w.fieldFixed(2, &[_]u8{0xAA});
    try testing.expectError(error.IdNotAscending, w.fieldFixed(1, &[_]u8{0xBB}));
}

test "duplicate id rejected" {
    var w = TaggedWriter.init(testing.allocator);
    defer w.deinit();
    try w.fieldFixed(5, &[_]u8{0xAA});
    try testing.expectError(error.IdNotAscending, w.fieldFixed(5, &[_]u8{0xBB}));
}

test "duplicate id rejected across field kinds" {
    // The ascending check is on the writer's cursor, independent of which
    // `field*` method is called.
    var w = TaggedWriter.init(testing.allocator);
    defer w.deinit();
    try w.fieldBlob(3, .varint, "hi");
    try testing.expectError(error.IdNotAscending, w.fieldFixed(3, &[_]u8{ 0x01, 0x02, 0x03, 0x04 }));
}

// ---- field ID range -------------------------------------------------------

test "id zero rejected" {
    var w = TaggedWriter.init(testing.allocator);
    defer w.deinit();
    try testing.expectError(error.IdOutOfRange, w.fieldFixed(0, &[_]u8{0xAA}));
}

test "id one past max rejected" {
    var w = TaggedWriter.init(testing.allocator);
    defer w.deinit();
    try testing.expectError(error.IdOutOfRange, w.fieldFixed(MAX_FIELD_ID_TEST + 1, &[_]u8{0xAA}));
}

test "id at max accepted" {
    var w = TaggedWriter.init(testing.allocator);
    defer w.deinit();
    try w.fieldFixed(MAX_FIELD_ID_TEST, &[_]u8{0xAA});
    const bytes = try w.finish();
    defer testing.allocator.free(bytes);
    try testing.expect(bytes.len != 0);
}

// ---- fixed-width payload sizes --------------------------------------------

test "fixed width zero bytes rejected" {
    var w = TaggedWriter.init(testing.allocator);
    defer w.deinit();
    try testing.expectError(error.BadFixedWidth, w.fieldFixed(1, &[_]u8{}));
}

test "fixed width three bytes rejected" {
    var w = TaggedWriter.init(testing.allocator);
    defer w.deinit();
    try testing.expectError(error.BadFixedWidth, w.fieldFixed(1, &[_]u8{ 0x01, 0x02, 0x03 }));
}

test "fixed width nine bytes rejected" {
    var w = TaggedWriter.init(testing.allocator);
    defer w.deinit();
    try testing.expectError(error.BadFixedWidth, w.fieldFixed(1, &([_]u8{0} ** 9)));
}

test "fixed widths one two four eight accepted" {
    const widths = [_]usize{ 1, 2, 4, 8 };
    for (widths) |width| {
        var w = TaggedWriter.init(testing.allocator);
        defer w.deinit();
        const buf = try testing.allocator.alloc(u8, width);
        defer testing.allocator.free(buf);
        @memset(buf, 0);
        try w.fieldFixed(1, buf);
    }
}

// ---- length-prefix overflow -------------------------------------------------

test "len_2 overflow rejected" {
    // u16::MAX + 1 bytes: one past what a LEN_U16 prefix can express.
    const bytes = try testing.allocator.alloc(u8, @as(usize, std.math.maxInt(u16)) + 1);
    defer testing.allocator.free(bytes);
    @memset(bytes, 0);
    var w = TaggedWriter.init(testing.allocator);
    defer w.deinit();
    try testing.expectError(error.LengthTooLarge, w.fieldBlob(1, .u16, bytes));
}

test "len_2 at max accepted" {
    const bytes = try testing.allocator.alloc(u8, std.math.maxInt(u16));
    defer testing.allocator.free(bytes);
    @memset(bytes, 0);
    var w = TaggedWriter.init(testing.allocator);
    defer w.deinit();
    try w.fieldBlob(1, .u16, bytes);
}

// ---- LEN_VARINT never overflows (full u64 range) --------------------------------

test "len_varint never reports length too large for realistic sizes" {
    // LEN_VARINT's length role covers the full u64 range, so no practically
    // constructible slice can exceed it; only the fixed-width prefixes have
    // a `LengthTooLarge` failure mode.
    const bytes = try testing.allocator.alloc(u8, 1024);
    defer testing.allocator.free(bytes);
    @memset(bytes, 0);
    var w = TaggedWriter.init(testing.allocator);
    defer w.deinit();
    try w.fieldBlob(1, .varint, bytes);
}

test "beginList and item helpers match manual encoding" {
    var w = TaggedWriter.init(testing.allocator);
    defer w.deinit();
    try w.beginList(1, .varint);
    try w.beginItem(.varint);
    try w.fieldFixed(1, &[_]u8{0x2A});
    try w.endItem();
    try w.itemBlob(.varint, "hi");
    try w.endList();
    try w.beginList(2, .varint);
    try w.itemVarint(4, 0);
    try w.itemVarint(4, 300);
    try w.endList();
    try w.beginList(3, .varint);
    try w.itemZigzag(4, 0);
    try w.itemZigzag(4, 0xFFFF_FFFF);
    try w.itemZigzag(4, 1);
    try w.endList();
    const got = try w.finish();
    defer testing.allocator.free(got);

    var exp = TaggedWriter.init(testing.allocator);
    defer exp.deinit();
    try exp.fieldBlob(1, .varint, &[_]u8{ 0x02, 0x08, 0x2A, 0x02, 'h', 'i' });
    try exp.fieldBlob(2, .varint, &[_]u8{ 0x00, 0xAC, 0x02 });
    try exp.fieldBlob(3, .varint, &[_]u8{ 0x00, 0x01, 0x02 });
    const want = try exp.finish();
    defer testing.allocator.free(want);
    try testing.expectEqualSlices(u8, want, got);
}

test "list frame misuse rejected" {
    var w = TaggedWriter.init(testing.allocator);
    defer w.deinit();
    try testing.expectError(error.UnbalancedNesting, w.endList());
    try testing.expectError(error.UnbalancedNesting, w.beginItem(.varint));
    try w.beginList(1, .varint);
    try testing.expectError(error.UnbalancedNesting, w.fieldFixed(1, &[_]u8{1}));
    try testing.expectError(error.UnbalancedNesting, w.endBlob());
    try w.beginItem(.varint);
    try testing.expectError(error.UnbalancedNesting, w.endList());
    try w.fieldFixed(1, &[_]u8{42});
    try w.endItem();
    try w.endList();
    const bytes = try w.finish();
    testing.allocator.free(bytes);
}
