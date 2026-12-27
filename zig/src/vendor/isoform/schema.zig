//! Exact writer schemas and allocation-free schema-aware tagged validation.
//! Schema owns its artifact and descriptors; views borrow both schema and bytes.
const std = @import("std");
const wire = @import("reader.zig");
const writer = @import("writer.zig");
const varint = @import("varint.zig");
const Budgets = @import("budgets.zig").Budgets;

pub const Kind = enum { fixed, blob, repetition };
pub const ElementPacking = enum(u8) { none = 0, varint = 1, zigzag = 2 };
pub const Field = struct {
    id: u32,
    name: []const u8,
    kind: Kind,
    optional: bool,
    width: u8 = 0,
    hint: writer.LengthEncoding = .varint,
    message: ?u16 = null,
    element_blob: bool = false,
    element_width: u8 = 0,
    element_message: ?u16 = null,
    offset_width: u8 = 4,
    size_prefix: u8 = 4,
    count_prefix: u8 = 4,
    alignment: u8 = 1,
    element_offset_width: ?u8 = null,
    element_packing: ElementPacking = .none,

    pub fn wireHint(self: Field) wire.WireHint {
        if (self.kind == .fixed) return switch (self.width) {
            1 => .fix1,
            2 => .fix2,
            4 => .fix4,
            8 => .fix8,
            else => unreachable,
        };
        return switch (self.hint) {
            .varint => .len_varint,
            .u16 => .len_u16,
            .u32 => .len_u32,
        };
    }
    pub fn reference(self: Field) ?u16 {
        return if (self.kind == .blob) self.message else self.element_message;
    }
};
pub const Message = struct {
    name: []const u8,
    skip_unknown: bool,
    fields: []const Field,
    pub fn field(self: Message, id: u32) ?*const Field {
        var lo: usize = 0;
        var hi = self.fields.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.fields[mid].id < id) lo = mid + 1 else hi = mid;
        }
        return if (lo < self.fields.len and self.fields[lo].id == id) &self.fields[lo] else null;
    }
};

pub const MetadataEntry = struct {
    key: []const u8,
    value: []const u8,
};

pub const Schema = struct {
    arena: std.heap.ArenaAllocator,
    artifact: []const u8,
    messages: []const Message,
    metadata: []const MetadataEntry = &.{},

    /// Load a canonical schema artifact. Retired and unknown attributes are errors.
    pub fn decode(allocator: std.mem.Allocator, bytes: []const u8, budgets: Budgets) !Schema {
        if (bytes.len > budgets.max_message_size) return error.BudgetSize;
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const owned = try a.dupe(u8, bytes);
        const top = try scan(owned, budgets, .schema);
        if (readUInt(try required(top[1])) != 1) return error.BadVersion;
        const top_index = readUInt(try required(top[2]));
        if (budgets.max_depth < 1) return error.BudgetDepth;
        var messages: std.ArrayList(Message) = .empty;
        var iter = Elements.init(try required(top[3]), 4, budgets.max_count);
        var names: std.StringHashMap(void) = .init(sa);
        while (try iter.next()) |mb| {
            if (messages.items.len == 65536) return error.BadRef;
            const m = try scan(mb, budgets, .message);
            const policy = (try required(m[1]))[0];
            if (policy > 1) return error.BadEnum;
            if (budgets.max_depth < 2) return error.BudgetDepth;
            var fields: std.ArrayList(Field) = .empty;
            var fi = Elements.init(try required(m[2]), 4, budgets.max_count);
            var last_id: u32 = 0;
            var field_names: std.StringHashMap(void) = .init(sa);
            while (try fi.next()) |fb| try fields.append(a, try parseField(fb, budgets));
            for (fields.items) |f| {
                if (f.id <= last_id) return error.IdOrder;
                last_id = f.id;
                if ((try field_names.getOrPut(f.name)).found_existing) return error.NameDup;
            }
            const name = try parseName(m[3]);
            try checkDoc(m[5]);
            try messages.append(a, .{ .name = name, .skip_unknown = policy == 1, .fields = try fields.toOwnedSlice(a) });
        }
        for (messages.items) |m| if ((try names.getOrPut(m.name)).found_existing) {
            return error.NameDup;
        };
        if (messages.items.len == 0) return error.BadRef;
        for (messages.items) |m| for (m.fields) |f| {
            if (f.reference()) |r| if (r >= messages.items.len) return error.BadRef;
        };
        if (top_index >= messages.items.len) return error.BadRef;
        if (top_index != 0) return error.BadOrder;
        // Canonical first-visit preorder, without recursing on schema graphs.
        const seen = try sa.alloc(bool, messages.items.len);
        @memset(seen, false);
        const Frame = struct { index: u16, next: usize };
        var stack: std.ArrayList(Frame) = .empty;
        try stack.append(sa, .{ .index = 0, .next = 0 });
        seen[0] = true;
        var visited: usize = 1;
        while (stack.items.len != 0) {
            const frame = &stack.items[stack.items.len - 1];
            const fields = messages.items[frame.index].fields;
            if (frame.next == fields.len) {
                _ = stack.pop();
                continue;
            }
            const f = fields[frame.next];
            frame.next += 1;
            if (f.reference()) |ref| if (!seen[ref]) {
                if (ref != visited) return error.BadOrder;
                seen[ref] = true;
                visited += 1;
                try stack.append(sa, .{ .index = ref, .next = 0 });
            };
        }
        if (visited != messages.items.len) return error.BadOrder;
        var metadata_list: std.ArrayList(MetadataEntry) = .empty;
        if (top[4]) |mp| {
            if (mp.len == 0) return error.BadPresence;
            var miter = Elements.init(mp, 4, budgets.max_count);
            var prev_key: ?[]const u8 = null;
            while (try miter.next()) |entry_bytes| {
                const me = try scan(entry_bytes, budgets, .metadata);
                const key = try required(me[1]);
                const val = try required(me[2]);
                if (key.len == 0) return error.NameMissing;
                if (!std.unicode.utf8ValidateSlice(key)) return error.BadUtf8;
                if (prev_key) |pk| {
                    if (std.mem.order(u8, key, pk) != .gt) return error.BadOrder;
                }
                prev_key = key;
                try metadata_list.append(a, .{ .key = key, .value = val });
            }
        }
        return .{
            .arena = arena,
            .artifact = owned,
            .messages = try messages.toOwnedSlice(a),
            .metadata = try metadata_list.toOwnedSlice(a),
        };
    }
    pub fn deinit(self: *Schema) void {
        self.arena.deinit();
        self.* = undefined;
    }
    pub fn typeIndex(self: *const Schema, name: []const u8) ?u16 {
        for (self.messages, 0..) |m, i| if (std.mem.eql(u8, m.name, name)) return @intCast(i);
        return null;
    }
    pub fn decodeTagged(self: *const Schema, type_index: u16, bytes: []const u8, budgets: Budgets) !TaggedView {
        if (type_index >= self.messages.len) return error.UnknownType;
        try self.validateTagged(type_index, bytes, budgets, 0);
        return .{ .schema = self, .type_index = type_index, .bytes = bytes, .budgets = budgets };
    }
    pub fn validateTagged(self: *const Schema, type_index: u16, bytes: []const u8, budgets: Budgets, depth: u32) anyerror!void {
        if (depth > budgets.max_depth) return error.BudgetDepth;
        const m = self.messages[type_index];
        var reader = try wire.TaggedReader.init(bytes, budgets);
        var next: usize = 0;
        var missing = false;
        while (try reader.next()) |rec| {
            while (next < m.fields.len and m.fields[next].id < rec.id) : (next += 1) {
                if (!m.fields[next].optional) missing = true;
            }
            if (next == m.fields.len or m.fields[next].id != rec.id) {
                if (!m.skip_unknown) return error.UnknownField;
                continue;
            }
            const f = m.fields[next];
            next += 1;
            if (rec.hint != f.wireHint()) return error.HintMismatch;
            switch (f.kind) {
                .fixed => {},
                .blob => if (f.message) |ref| {
                    try self.validateTagged(ref, rec.payload, budgets, try nextDepth(depth, budgets));
                },
                .repetition => {
                    if (!f.element_blob) {
                        if (f.element_packing == .none) {
                            if (rec.payload.len % f.element_width != 0) return error.RepDivisibility;
                            if (rec.payload.len / f.element_width > budgets.max_count) return error.BudgetCount;
                        } else {
                            var off: usize = 0;
                            var count: u64 = 0;
                            while (off < rec.payload.len) {
                                const d = varint.decodeLength(rec.payload[off..]) catch |e| {
                                    return if (e == error.Truncated) error.RepWalk else e;
                                };
                                off += d.len;
                                if (!varint.fitsWidth(d.value, f.element_width)) return error.VarintRange;
                                count += 1;
                                if (count > budgets.max_count) return error.BudgetCount;
                            }
                        }
                    } else {
                        var elems = Elements.initPacked(rec.payload, f.element_width, f.element_packing, budgets.max_count);
                        while (try elems.next()) |elem| if (f.element_message) |ref| {
                            try self.validateTagged(ref, elem, budgets, try nextDepth(depth, budgets));
                        };
                    }
                },
            }
        }
        for (m.fields[next..]) |f| if (!f.optional) {
            missing = true;
        };
        if (missing) return error.RequiredMissing;
    }
};

/// A validated message retaining its exact schema and original bytes, including unknown fields.
pub const TaggedView = struct {
    schema: *const Schema,
    type_index: u16,
    bytes: []const u8,
    budgets: Budgets,
    pub fn field(self: TaggedView, id: u32) ?[]const u8 {
        if (self.schema.messages[self.type_index].field(id) == null) return null;
        var reader = wire.TaggedReader.init(self.bytes, self.budgets) catch unreachable;
        while (reader.next() catch unreachable) |rec| {
            if (rec.id == id) return rec.payload;
            if (rec.id > id) return null;
        }
        return null;
    }
    /// Re-emit the original canonical bytes, preserving unknown fields.
    pub fn encode(self: TaggedView, allocator: std.mem.Allocator) ![]u8 {
        return allocator.dupe(u8, self.bytes);
    }
};

/// Checked construction using the shared structural writer and schema validator.
pub const MessageWriter = struct {
    writer: writer.TaggedWriter,
    schema: *const Schema,
    type_index: u16,
    budgets: Budgets,
    pub fn init(a: std.mem.Allocator, schema: *const Schema, type_index: u16, budgets: Budgets) !MessageWriter {
        if (type_index >= schema.messages.len) return error.UnknownType;
        return .{ .writer = writer.TaggedWriter.init(a), .schema = schema, .type_index = type_index, .budgets = budgets };
    }
    pub fn deinit(self: *MessageWriter) void {
        self.writer.deinit();
    }
    pub fn fixed(self: *MessageWriter, id: u32, bytes: []const u8) !void {
        try self.writer.fieldFixed(id, bytes);
    }
    pub fn blob(self: *MessageWriter, id: u32, bytes: []const u8) !void {
        const f = self.schema.messages[self.type_index].field(id) orelse return error.UnknownField;
        if (f.kind == .fixed) return error.HintMismatch;
        try self.writer.fieldBlob(id, f.hint, bytes);
    }
    pub fn finish(self: *MessageWriter) ![]u8 {
        const bytes = try self.writer.finish();
        errdefer self.writer.allocator.free(bytes);
        _ = try self.schema.decodeTagged(self.type_index, bytes, self.budgets);
        return bytes;
    }
};

pub const Elements = struct {
    bytes: []const u8,
    width: u8,
    packing: ElementPacking = .none,
    max_count: u64,
    count: u64 = 0,
    offset: usize = 0,
    pub fn init(bytes: []const u8, width: u8, max_count: u64) Elements {
        return .{ .bytes = bytes, .width = width, .packing = .none, .max_count = max_count };
    }
    pub fn initPacked(bytes: []const u8, width: u8, packing: ElementPacking, max_count: u64) Elements {
        return .{ .bytes = bytes, .width = width, .packing = packing, .max_count = max_count };
    }
    pub fn next(self: *Elements) !?[]const u8 {
        if (self.offset == self.bytes.len) return null;
        var size: u64 = undefined;
        if (self.packing == .varint) {
            const d = varint.decodeLength(self.bytes[self.offset..]) catch |e| {
                return if (e == error.Truncated) error.RepWalk else e;
            };
            self.offset += d.len;
            size = d.value;
            if (size > self.bytes.len - self.offset) return error.RepWalk;
            if (!varint.fitsWidth(size, self.width)) return error.HintOverflow;
        } else {
            if (self.bytes.len - self.offset < self.width) return error.RepWalk;
            size = readUInt(self.bytes[self.offset..][0..self.width]);
            self.offset += self.width;
            if (size > self.bytes.len - self.offset) return error.RepWalk;
        }
        if (self.count == self.max_count) return error.BudgetCount;
        const out = self.bytes[self.offset..][0..@intCast(size)];
        self.offset += @intCast(size);
        self.count += 1;
        return out;
    }
};
pub fn readUInt(bytes: []const u8) u64 {
    var out: u64 = 0;
    for (bytes, 0..) |b, i| out |= @as(u64, b) << @as(u6, @intCast(i * 8));
    return out;
}
pub fn nextDepth(depth: u32, budgets: Budgets) !u32 {
    if (depth >= budgets.max_depth) return error.BudgetDepth;
    return depth + 1;
}
const Records = [19]?[]const u8;
const Meta = enum { schema, message, field, metadata };
fn scan(bytes: []const u8, budgets: Budgets, meta: Meta) !Records {
    var out: Records = @splat(null);
    var reader = try wire.TaggedReader.init(bytes, budgets);
    while (try reader.next()) |rec| {
        const expected: wire.WireHint = switch (meta) {
            .schema => switch (rec.id) {
                1, 2 => .fix2,
                3, 4 => .len_varint,
                else => return error.UnknownField,
            },
            .metadata => switch (rec.id) {
                1, 2 => .len_varint,
                else => return error.UnknownField,
            },
            .message => switch (rec.id) {
                1 => .fix1,
                2, 3, 5 => .len_varint,
                else => return error.UnknownField,
            },
            .field => switch (rec.id) {
                1 => .fix4,
                2...5, 7, 8, 13...18 => .fix1,
                6, 9, 11 => .fix2,
                10, 12 => .len_varint,
                else => return error.UnknownField,
            },
        };
        if (rec.hint != expected) return error.HintMismatch;
        out[rec.id] = rec.payload;
    }
    return out;
}
fn required(v: ?[]const u8) ![]const u8 {
    return v orelse error.RequiredMissing;
}
fn parseName(v: ?[]const u8) ![]const u8 {
    const b = v orelse return error.NameMissing;
    if (b.len == 0 or !std.unicode.utf8ValidateSlice(b)) return error.NameMissing;
    return b;
}
fn checkDoc(v: ?[]const u8) !void {
    if (v) |b| if (!std.unicode.utf8ValidateSlice(b)) {
        return error.BadUtf8;
    };
}
fn widthValid(w: u8) bool {
    return w == 1 or w == 2 or w == 4 or w == 8;
}
fn byte(v: ?[]const u8) ?u8 {
    return if (v) |b| b[0] else null;
}
fn parseField(bytes: []const u8, budgets: Budgets) !Field {
    const r = try scan(bytes, budgets, .field);
    const id: u32 = @intCast(readUInt(try required(r[1])));
    if (id == 0) return error.IdZero;
    if (id > (1 << 29) - 1) return error.IdOutOfRange;
    const kind = (try required(r[2]))[0];
    const optional = (try required(r[3]))[0];
    if (kind > 2 or optional > 1) return error.BadEnum;
    for ([_]usize{ 4, 8, 13, 14, 15, 17 }) |i| if (byte(r[i])) |v| {
        if (!widthValid(v) or (i == 13 and v == 1)) return error.BadEnum;
    };
    if (byte(r[5])) |v| if (v > 2) {
        return error.BadEnum;
    };
    if (byte(r[7])) |v| if (v > 1) {
        return error.BadEnum;
    };
    if (byte(r[16])) |v| if (v < 2 or v > 128 or !std.math.isPowerOfTwo(v)) {
        return error.BadEnum;
    };
    if (byte(r[18])) |v| if (v != 1 and v != 2) {
        return error.BadEnum;
    };
    const fixed = kind == 0;
    const blob = kind == 1;
    const rep = kind == 2;
    if ((r[4] != null) != fixed or (r[5] != null) == fixed or (r[7] != null) != rep or (r[8] != null) != rep) return error.BadPresence;
    if (r[6] != null and !blob) return error.BadPresence;
    if (r[9] != null and (!rep or byte(r[7]).? != 1)) return error.BadPresence;
    if (r[13] != null and fixed) return error.BadPresence;
    if (r[14] != null and !blob) return error.BadPresence;
    if (r[15] != null and !rep) return error.BadPresence;
    if (r[17] != null and (!rep or byte(r[7]).? != 1)) return error.BadPresence;
    if (byte(r[18])) |v| {
        if (!rep or byte(r[8]).? == 1) return error.BadPresence;
        if (v == 2 and byte(r[7]).? != 0) return error.BadPresence;
    }
    const default_size: u8 = if (byte(r[5]) == 1) 2 else 4;
    if (byte(r[13]) == 4 or byte(r[14]) == default_size or byte(r[15]) == 4) return error.BadPresence;
    const name = try parseName(r[10]);
    try checkDoc(r[12]);
    return .{
        .id = id,
        .name = name,
        .kind = @enumFromInt(kind),
        .optional = optional == 1,
        .width = byte(r[4]) orelse 0,
        .hint = switch (byte(r[5]) orelse 0) {
            0 => .varint,
            1 => .u16,
            2 => .u32,
            else => unreachable,
        },
        .message = if (r[6]) |b| @intCast(readUInt(b)) else null,
        .element_blob = byte(r[7]) == 1,
        .element_width = byte(r[8]) orelse 0,
        .element_message = if (r[9]) |b| @intCast(readUInt(b)) else null,
        .offset_width = byte(r[13]) orelse 4,
        .size_prefix = byte(r[14]) orelse default_size,
        .count_prefix = byte(r[15]) orelse 4,
        .alignment = byte(r[16]) orelse 1,
        .element_offset_width = byte(r[17]),
        .element_packing = switch (byte(r[18]) orelse 0) {
            0 => .none,
            1 => .varint,
            2 => .zigzag,
            else => unreachable,
        },
    };
}

/// Digest of the complete artifact, including names and binding metadata.
pub fn artifactHash(schema: *const Schema) [32]u8 {
    var h = std.crypto.hash.Blake3.init(.{});
    h.update("isoform/artifact/v1\n");
    h.update(schema.artifact);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return digest;
}

/// Structural identity of a selected reachable graph, excluding presentation metadata.
pub fn layoutHash(schema: *const Schema, a: std.mem.Allocator, type_index: u16) ![32]u8 {
    if (type_index >= schema.messages.len) return error.UnknownType;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const mapping = try tmp.alloc(?u16, schema.messages.len);
    @memset(mapping, null);
    var order: std.ArrayList(u16) = .empty;
    const Frame = struct { index: u16, next: usize };
    var stack: std.ArrayList(Frame) = .empty;
    mapping[type_index] = 0;
    try order.append(tmp, type_index);
    try stack.append(tmp, .{ .index = type_index, .next = 0 });
    while (stack.items.len > 0) {
        const frame = &stack.items[stack.items.len - 1];
        const fields = schema.messages[frame.index].fields;
        if (frame.next == fields.len) {
            _ = stack.pop();
            continue;
        }
        const f = fields[frame.next];
        frame.next += 1;
        if (f.reference()) |ref| if (mapping[ref] == null) {
            mapping[ref] = @intCast(order.items.len);
            try order.append(tmp, ref);
            try stack.append(tmp, .{ .index = ref, .next = 0 });
        };
    }
    var messages: std.ArrayList(u8) = .empty;
    for (order.items) |idx| {
        const m = schema.messages[idx];
        var fields: std.ArrayList(u8) = .empty;
        for (m.fields) |f| {
            var fw = writer.TaggedWriter.init(tmp);
            try fixedNumber(&fw, 1, 4, f.id);
            try fixedNumber(&fw, 2, 1, @intFromEnum(f.kind));
            try fixedNumber(&fw, 3, 1, @intFromBool(f.optional));
            if (f.kind == .fixed) try fixedNumber(&fw, 4, 1, f.width) else try fixedNumber(&fw, 5, 1, switch (f.hint) {
                .varint => @as(u8, 0),
                .u16 => 1,
                .u32 => 2,
            });
            if (f.message) |ref| try fixedNumber(&fw, 6, 2, mapping[ref].?);
            if (f.kind == .repetition) {
                try fixedNumber(&fw, 7, 1, @intFromBool(f.element_blob));
                try fixedNumber(&fw, 8, 1, f.element_width);
            }
            if (f.element_message) |ref| try fixedNumber(&fw, 9, 2, mapping[ref].?);
            if (f.offset_width != 4) try fixedNumber(&fw, 13, 1, f.offset_width);
            const default_size: u8 = if (f.hint == .u16) 2 else 4;
            if (f.kind == .blob and f.size_prefix != default_size) try fixedNumber(&fw, 14, 1, f.size_prefix);
            if (f.count_prefix != 4) try fixedNumber(&fw, 15, 1, f.count_prefix);
            if (f.alignment != 1) try fixedNumber(&fw, 16, 1, f.alignment);
            if (f.element_offset_width) |w| try fixedNumber(&fw, 17, 1, w);
            if (f.element_packing != .none) try fixedNumber(&fw, 18, 1, @intFromEnum(f.element_packing));
            try appendElement(&fields, tmp, try fw.finish());
        }
        var mw = writer.TaggedWriter.init(tmp);
        try fixedNumber(&mw, 1, 1, @intFromBool(m.skip_unknown));
        try mw.fieldBlob(2, .varint, fields.items);
        try appendElement(&messages, tmp, try mw.finish());
    }
    var root = writer.TaggedWriter.init(tmp);
    try fixedNumber(&root, 1, 2, 1);
    try fixedNumber(&root, 2, 2, 0);
    try root.fieldBlob(3, .varint, messages.items);
    const projection = try root.finish();
    var h = std.crypto.hash.Blake3.init(.{});
    h.update("isoform/layout/v1\n");
    h.update(projection);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return digest;
}
fn fixedNumber(w: *writer.TaggedWriter, id: u32, width: u8, n: u64) !void {
    var b: [8]u8 = undefined;
    for (b[0..width], 0..) |*v, i| v.* = @truncate(n >> @as(u6, @intCast(i * 8)));
    try w.fieldFixed(id, b[0..width]);
}
fn appendElement(list: *std.ArrayList(u8), a: std.mem.Allocator, bytes: []const u8) !void {
    const n = std.math.cast(u32, bytes.len) orelse return error.Overflow;
    var prefix: [4]u8 = undefined;
    std.mem.writeInt(u32, &prefix, n, .little);
    try list.appendSlice(a, &prefix);
    try list.appendSlice(a, bytes);
}
