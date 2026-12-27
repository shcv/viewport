//! Canonical positioned layouts, verification, borrowed views, and transcoding.
//! LayoutSet borrows an immutable Schema; views borrow layouts and immutable bytes.
const std = @import("std");
const s = @import("schema.zig");
const wire = @import("reader.zig");
const writer = @import("writer.zig");
const varint = @import("varint.zig");
const Budgets = @import("budgets.zig").Budgets;
const readUInt = s.readUInt;
const Allocator = std.mem.Allocator;

pub const Slot = struct { offset: usize, width: u8, bit: ?usize };
pub const Region = struct { slots: []const Slot, bitmap_size: usize, optional_count: usize, size: usize };
pub const LayoutSet = struct {
    arena: std.heap.ArenaAllocator,
    schema: *const s.Schema,
    regions: []const Region,
    pub fn compile(a: Allocator, schema: *const s.Schema) !LayoutSet {
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const allocator = arena.allocator();
        const regions = try allocator.alloc(Region, schema.messages.len);
        for (schema.messages, regions) |msg, *r| {
            var n: usize = 0;
            for (msg.fields) |f| if (f.optional) {
                n += 1;
            };
            const bitmap = (n + 7) / 8;
            var cursor = bitmap;
            var bit: usize = 0;
            const slots = try allocator.alloc(Slot, msg.fields.len);
            for (msg.fields, slots) |f, *slot| {
                cursor = try aligned(cursor, f.alignment);
                slot.* = .{ .offset = cursor, .width = if (f.kind == .fixed) f.width else f.offset_width, .bit = if (f.optional) bit else null };
                if (f.optional) bit += 1;
                cursor = try add(cursor, slot.width);
            }
            r.* = .{ .slots = slots, .bitmap_size = bitmap, .optional_count = n, .size = cursor };
        }
        return .{ .arena = arena, .schema = schema, .regions = regions };
    }
    pub fn deinit(self: *LayoutSet) void {
        self.arena.deinit();
        self.* = undefined;
    }
    pub fn verify(self: *const LayoutSet, type_index: u16, bytes: []const u8, budgets: Budgets) !View {
        if (type_index >= self.regions.len) return error.UnknownType;
        _ = try verifyRegion(self, type_index, bytes, budgets, 0);
        return .{ .layouts = self, .type_index = type_index, .bytes = bytes };
    }
    pub fn toPositioned(self: *const LayoutSet, a: Allocator, type_index: u16, tagged: []const u8, budgets: Budgets) ![]u8 {
        _ = try self.schema.decodeTagged(type_index, tagged, budgets);
        return emitRegion(self, a, type_index, tagged, budgets);
    }
};

/// Fully verified canonical bytes. Construct with LayoutSet.verify.
pub const View = struct {
    layouts: *const LayoutSet,
    type_index: u16,
    bytes: []const u8,
    fn index(self: View, id: u32) ?usize {
        const fields = self.layouts.schema.messages[self.type_index].fields;
        var lo: usize = 0;
        var hi: usize = fields.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (fields[mid].id < id) lo = mid + 1 else if (fields[mid].id > id) hi = mid else return mid;
        }
        return null;
    }
    fn has(self: View, i: usize) bool {
        return present(self.bytes, self.layouts.regions[self.type_index].slots[i]);
    }
    pub fn contains(self: View, id: u32) bool {
        return self.has(self.index(id) orelse return false);
    }
    pub fn fixed(self: View, id: u32) ?[]const u8 {
        const i = self.index(id) orelse return null;
        const f = self.layouts.schema.messages[self.type_index].fields[i];
        if (f.kind != .fixed or !self.has(i)) return null;
        const slot = self.layouts.regions[self.type_index].slots[i];
        return self.bytes[slot.offset..][0..slot.width];
    }
    fn blobAt(self: View, i: usize) []const u8 {
        const f = self.layouts.schema.messages[self.type_index].fields[i];
        const slot = self.layouts.regions[self.type_index].slots[i];
        const off = slot.offset + @as(usize, @intCast(readUInt(self.bytes[slot.offset..][0..slot.width])));
        const size: usize = @intCast(readUInt(self.bytes[off..][0..f.size_prefix]));
        return self.bytes[off + f.size_prefix ..][0..size];
    }
    pub fn blob(self: View, id: u32) ?[]const u8 {
        const i = self.index(id) orelse return null;
        const f = self.layouts.schema.messages[self.type_index].fields[i];
        if (f.kind != .blob or f.message != null or !self.has(i)) return null;
        return self.blobAt(i);
    }
    pub fn message(self: View, id: u32) ?View {
        const i = self.index(id) orelse return null;
        const f = self.layouts.schema.messages[self.type_index].fields[i];
        if (f.kind != .blob or !self.has(i)) return null;
        return .{ .layouts = self.layouts, .type_index = f.message orelse return null, .bytes = self.blobAt(i) };
    }
    pub fn repetition(self: View, id: u32) ?Repetition {
        const i = self.index(id) orelse return null;
        const f = self.layouts.schema.messages[self.type_index].fields[i];
        if (f.kind != .repetition or !self.has(i)) return null;
        const slot = self.layouts.regions[self.type_index].slots[i];
        const off = slot.offset + @as(usize, @intCast(readUInt(self.bytes[slot.offset..][0..slot.width])));
        const count: usize = @intCast(readUInt(self.bytes[off..][0..f.count_prefix]));
        return .{ .layouts = self.layouts, .field = f, .count = count, .data = self.bytes[off + f.count_prefix ..] };
    }
    pub fn toTagged(self: View, a: Allocator) anyerror![]u8 {
        var out = writer.TaggedWriter.init(a);
        defer out.deinit();
        for (self.layouts.schema.messages[self.type_index].fields, 0..) |f, i| {
            if (!self.has(i)) continue;
            switch (f.kind) {
                .fixed => try out.fieldFixed(f.id, self.fixed(f.id).?),
                .blob => {
                    if (f.message != null) {
                        const nested = try self.message(f.id).?.toTagged(a);
                        defer a.free(nested);
                        try out.fieldBlob(f.id, f.hint, nested);
                    } else try out.fieldBlob(f.id, f.hint, self.blob(f.id).?);
                },
                .repetition => {
                    var content: std.ArrayList(u8) = .empty;
                    defer content.deinit(a);
                    var it = self.repetition(f.id).?.iterator();
                    while (it.next()) |elem| {
                        if (f.element_message) |ref| {
                            const nested = try (View{ .layouts = self.layouts, .type_index = ref, .bytes = elem }).toTagged(a);
                            defer a.free(nested);
                            if (f.element_packing == .varint) {
                                try varint.encode(&content, a, nested.len);
                            } else {
                                try appendUInt(&content, a, f.element_width, nested.len, std.math.maxInt(usize));
                            }
                            try content.appendSlice(a, nested);
                        } else if (f.element_blob) {
                            if (f.element_packing == .varint) {
                                try varint.encode(&content, a, elem.len);
                            } else {
                                try appendUInt(&content, a, f.element_width, elem.len, std.math.maxInt(usize));
                            }
                            try content.appendSlice(a, elem);
                        } else if (f.element_packing != .none) {
                            const w = readUInt(elem);
                            const v = if (f.element_packing == .zigzag) varint.zigzagEncode(w, f.element_width) else w;
                            try varint.encode(&content, a, v);
                        } else {
                            try content.appendSlice(a, elem);
                        }
                    }
                    try out.fieldBlob(f.id, f.hint, content.items);
                },
            }
        }
        return out.finish();
    }
};

pub const Repetition = struct {
    layouts: *const LayoutSet,
    field: s.Field,
    count: usize,
    data: []const u8,
    /// Constant-time for fixed or materialized-indexed lists; otherwise prefix walking.
    pub fn at(self: Repetition, i: usize) ?[]const u8 {
        if (i >= self.count) return null;
        if (!self.field.element_blob) return self.data[i * self.field.element_width ..][0..self.field.element_width];
        if (self.field.element_offset_width) |w| {
            const base = (self.count + 1) * w;
            const lo: usize = @intCast(readUInt(self.data[i * w ..][0..w]));
            const hi: usize = @intCast(readUInt(self.data[(i + 1) * w ..][0..w]));
            return self.data[base + lo .. base + hi];
        }
        var it = self.iterator();
        var n: usize = 0;
        while (it.next()) |elem| : (n += 1) if (n == i) return elem;
        unreachable;
    }
    pub fn message(self: Repetition, i: usize) ?View {
        const ref = self.field.element_message orelse return null;
        return .{ .layouts = self.layouts, .type_index = ref, .bytes = self.at(i) orelse return null };
    }
    pub fn iterator(self: Repetition) Iterator {
        return .{ .rep = self };
    }
    pub const Iterator = struct {
        rep: Repetition,
        index: usize = 0,
        cursor: usize = 0,
        pub fn next(self: *Iterator) ?[]const u8 {
            if (self.index == self.rep.count) return null;
            defer self.index += 1;
            if (!self.rep.field.element_blob or self.rep.field.element_offset_width != null) return self.rep.at(self.index);
            const w = self.rep.field.element_width;
            const len: usize = @intCast(readUInt(self.rep.data[self.cursor..][0..w]));
            self.cursor += w;
            const out = self.rep.data[self.cursor..][0..len];
            self.cursor += len;
            return out;
        }
    };
};

fn verifyRegion(layouts: *const LayoutSet, type_index: u16, bytes: []const u8, budgets: Budgets, depth: u32) anyerror!u64 {
    if (bytes.len > budgets.max_message_size) return error.BudgetSize;
    const region = layouts.regions[type_index];
    if (bytes.len < region.size) return error.Truncated;
    if (region.optional_count % 8 != 0) {
        const mask: u8 = @truncate(@as(u16, 255) << @as(u4, @intCast(region.optional_count % 8)));
        if (bytes[region.bitmap_size - 1] & mask != 0) return error.BitmapMismatch;
    }
    var slot_cursor = region.bitmap_size;
    var expected = region.size;
    var tagged_size: u64 = 0;
    for (layouts.schema.messages[type_index].fields, region.slots) |f, slot| {
        try zeros(bytes, slot_cursor, slot.offset);
        slot_cursor = slot.offset + slot.width;
        const has = present(bytes, slot);
        if (f.kind == .fixed) {
            if (!has) try zeros(bytes, slot.offset, slot_cursor) else tagged_size = try add64(tagged_size, headerSize(f) + f.width);
            continue;
        }
        const offset = readUInt(bytes[slot.offset..slot_cursor]);
        if (slot.bit != null) {
            if (has != (offset != 0)) return error.BitmapMismatch;
            if (!has) continue;
        }
        const pw = if (f.kind == .blob) f.size_prefix else f.count_prefix;
        const obj = (try aligned(try add(expected, pw), f.alignment)) - pw;
        try zeros(bytes, expected, obj);
        if (offset != obj - slot.offset) return error.OffsetInvalid;
        const start = try claim(bytes.len, obj, pw);
        const value = readUInt(bytes[obj..start]);
        var content: u64 = 0;
        if (f.kind == .blob) {
            expected = try claim(bytes.len, start, value);
            content = if (f.message) |ref| try verifyRegion(layouts, ref, bytes[start..expected], budgets, try s.nextDepth(depth, budgets)) else value;
        } else {
            if (value > budgets.max_count) return error.BudgetCount;
            const result = try verifyElements(layouts, f, bytes, start, value, budgets, depth);
            expected = result.end;
            content = result.tagged_size;
        }
        try hintCap(f.hint, content);
        tagged_size = try add64(tagged_size, try add64(headerSize(f) + lengthSize(f.hint, content), content));
    }
    if (expected != bytes.len) return error.ExtentTrailing;
    return tagged_size;
}
const Walk = struct { end: usize, tagged_size: u64 };
fn verifyElements(layouts: *const LayoutSet, f: s.Field, bytes: []const u8, start: usize, count: u64, budgets: Budgets, depth: u32) anyerror!Walk {
    if (!f.element_blob) {
        const size = try mul64(count, f.element_width);
        const end = try claim(bytes.len, start, size);
        if (f.element_packing == .none) {
            return .{ .end = end, .tagged_size = size };
        }
        var total: u64 = 0;
        var i: u64 = 0;
        while (i < count) : (i += 1) {
            const pos = start + @as(usize, @intCast(i)) * f.element_width;
            const w = readUInt(bytes[pos..][0..f.element_width]);
            const v = if (f.element_packing == .zigzag) varint.zigzagEncode(w, f.element_width) else w;
            total = try add64(total, varint.encodedLen(v));
        }
        return .{ .end = end, .tagged_size = total };
    }
    var cursor = start;
    var payload = start;
    var previous: u64 = 0;
    if (f.element_offset_width) |w| {
        payload = try claim(bytes.len, start, try mul64(try add64(count, 1), w));
        if (readUInt(bytes[start..][0..w]) != 0) return error.RepWalk;
    }
    var total: u64 = 0;
    var i: u64 = 0;
    while (i < count) : (i += 1) {
        var lo: usize = undefined;
        var hi: usize = undefined;
        if (f.element_offset_width) |w| {
            const entry = start + @as(usize, @intCast(i + 1)) * w;
            const next = readUInt(bytes[entry..][0..w]);
            if (next < previous) return error.RepWalk;
            lo = try claim(bytes.len, payload, previous);
            hi = try claim(bytes.len, payload, next);
            previous = next;
        } else {
            if (bytes.len - cursor < f.element_width) return error.RepWalk;
            const len = readUInt(bytes[cursor..][0..f.element_width]);
            lo = cursor + f.element_width;
            if (len > bytes.len - lo) return error.RepWalk;
            hi = lo + @as(usize, @intCast(len));
        }
        cursor = hi;
        const size: u64 = if (f.element_message) |ref| try verifyRegion(layouts, ref, bytes[lo..hi], budgets, try s.nextDepth(depth, budgets)) else hi - lo;
        if (size > maxWidth(f.element_width)) return error.HintOverflow;
        const prefix_len: u64 = if (f.element_packing == .varint) varint.encodedLen(size) else f.element_width;
        total = try add64(total, try add64(prefix_len, size));
    }
    if (f.element_offset_width != null) cursor = try claim(bytes.len, payload, previous);
    return .{ .end = cursor, .tagged_size = total };
}

fn emitRegion(layouts: *const LayoutSet, a: Allocator, type_index: u16, tagged: []const u8, budgets: Budgets) anyerror![]u8 {
    const region = layouts.regions[type_index];
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try growZero(&out, a, region.size, budgets.max_message_size);
    var reader = try wire.TaggedReader.init(tagged, budgets);
    const fields = layouts.schema.messages[type_index].fields;
    var i: usize = 0;
    while (try reader.next()) |rec| {
        while (i < fields.len and fields[i].id < rec.id) i += 1;
        if (i == fields.len or fields[i].id != rec.id) return error.UnknownRetained;
        const f = fields[i];
        const slot = region.slots[i];
        i += 1;
        if (slot.bit) |bit| out.items[bit / 8] |= @as(u8, 1) << @as(u3, @intCast(bit % 8));
        if (f.kind == .fixed) {
            @memcpy(out.items[slot.offset..][0..slot.width], rec.payload);
            continue;
        }
        const pw = if (f.kind == .blob) f.size_prefix else f.count_prefix;
        const obj = (try aligned(try add(out.items.len, pw), f.alignment)) - pw;
        try growZero(&out, a, obj, budgets.max_message_size);
        try putUInt(out.items[slot.offset..][0..slot.width], obj - slot.offset);
        if (f.kind == .blob) {
            const body = if (f.message) |ref| try emitRegion(layouts, a, ref, rec.payload, budgets) else rec.payload;
            defer if (f.message != null) a.free(body);
            try appendUInt(&out, a, pw, body.len, budgets.max_message_size);
            try appendBounded(&out, a, body, budgets.max_message_size);
        } else if (!f.element_blob) {
            if (f.element_packing == .none) {
                try appendUInt(&out, a, pw, rec.payload.len / f.element_width, budgets.max_message_size);
                try appendBounded(&out, a, rec.payload, budgets.max_message_size);
            } else {
                var off: usize = 0;
                var count: usize = 0;
                while (off < rec.payload.len) {
                    const d = try varint.decodeLength(rec.payload[off..]);
                    off += d.len;
                    count += 1;
                }
                try appendUInt(&out, a, pw, count, budgets.max_message_size);
                off = 0;
                while (off < rec.payload.len) {
                    const d = try varint.decodeLength(rec.payload[off..]);
                    off += d.len;
                    const word = if (f.element_packing == .zigzag) varint.zigzagDecode(d.value, f.element_width) else d.value;
                    try appendUInt(&out, a, f.element_width, word, budgets.max_message_size);
                }
            }
        } else {
            var elems = s.Elements.initPacked(rec.payload, f.element_width, f.element_packing, budgets.max_count);
            var count: usize = 0;
            while (try elems.next()) |_| count += 1;
            try appendUInt(&out, a, pw, count, budgets.max_message_size);
            const table = out.items.len;
            if (f.element_offset_width) |w| try growZero(&out, a, try add(table, try std.math.mul(usize, count + 1, w)), budgets.max_message_size);
            const payload = out.items.len;
            elems = s.Elements.initPacked(rec.payload, f.element_width, f.element_packing, budgets.max_count);
            var n: usize = 0;
            while (try elems.next()) |elem| {
                const body = if (f.element_message) |ref| try emitRegion(layouts, a, ref, elem, budgets) else elem;
                defer if (f.element_message != null) a.free(body);
                if (f.element_offset_width == null) try appendUInt(&out, a, f.element_width, body.len, budgets.max_message_size);
                try appendBounded(&out, a, body, budgets.max_message_size);
                n += 1;
                if (f.element_offset_width) |w| try putUInt(out.items[table + n * w ..][0..w], out.items.len - payload);
            }
        }
        if (out.items.len > budgets.max_message_size) return error.BudgetSize;
    }
    return out.toOwnedSlice(a);
}
fn present(bytes: []const u8, slot: Slot) bool {
    return if (slot.bit) |bit| bytes[bit / 8] & (@as(u8, 1) << @as(u3, @intCast(bit % 8))) != 0 else true;
}
fn add(a: usize, b: usize) !usize {
    return std.math.add(usize, a, b);
}
fn add64(a: u64, b: u64) !u64 {
    return std.math.add(u64, a, b);
}
fn mul64(a: u64, b: u64) !u64 {
    return std.math.mul(u64, a, b);
}
fn aligned(n: usize, alignment: u8) !usize {
    const remainder = n % alignment;
    return if (remainder == 0) n else add(n, alignment - remainder);
}
fn claim(len: usize, start: usize, size: u64) !usize {
    if (start > len or size > len - start) return error.Truncated;
    return start + @as(usize, @intCast(size));
}
fn zeros(bytes: []const u8, lo: usize, hi: usize) !void {
    if (hi > bytes.len) return error.Truncated;
    for (bytes[lo..hi]) |b| if (b != 0) return error.ZeroFillViolation;
}
fn maxWidth(w: u8) u64 {
    return if (w == 8) std.math.maxInt(u64) else (@as(u64, 1) << @as(u6, @intCast(w * 8))) - 1;
}
fn varintSize(v: u64) u64 {
    var n = v;
    var len: u64 = 1;
    while (n >= 128) : (n >>= 7) len += 1;
    return len;
}
fn headerSize(f: s.Field) u64 {
    return varintSize((@as(u64, f.id) << 3) | @intFromEnum(f.wireHint()));
}
fn lengthSize(h: writer.LengthEncoding, n: u64) u64 {
    return switch (h) {
        .varint => varintSize(n),
        .u16 => 2,
        .u32 => 4,
    };
}
fn hintCap(h: writer.LengthEncoding, n: u64) !void {
    if ((h == .u16 and n > 65535) or (h == .u32 and n > std.math.maxInt(u32))) return error.HintOverflow;
}
fn putUInt(out: []u8, n: u64) !void {
    if (n > maxWidth(@intCast(out.len))) return error.PrefixOverflow;
    for (out, 0..) |*b, i| b.* = @truncate(n >> @as(u6, @intCast(i * 8)));
}
fn appendUInt(out: *std.ArrayList(u8), a: Allocator, w: u8, n: u64, limit: usize) !void {
    var buf: [8]u8 = undefined;
    try putUInt(buf[0..w], n);
    try appendBounded(out, a, buf[0..w], limit);
}
fn growZero(out: *std.ArrayList(u8), a: Allocator, n: usize, limit: usize) !void {
    if (n > limit) return error.BudgetSize;
    const old = out.items.len;
    try out.resize(a, n);
    @memset(out.items[old..], 0);
}
fn appendBounded(out: *std.ArrayList(u8), a: Allocator, bytes: []const u8, limit: usize) !void {
    if (try add(out.items.len, bytes.len) > limit) return error.BudgetSize;
    try out.appendSlice(a, bytes);
}
