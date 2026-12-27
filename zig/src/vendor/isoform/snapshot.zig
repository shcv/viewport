//! Schema-retaining positioned snapshots (spec/snapshot.org).
//! Input bytes must remain immutable and live until Snapshot.deinit and all views expire.
const std = @import("std");
const s = @import("schema.zig");
const p = @import("positioned.zig");
const wire = @import("reader.zig");
const Writer = @import("writer.zig").TaggedWriter;
const Budgets = @import("budgets.zig").Budgets;
const Allocator = std.mem.Allocator;
const profile = "isoform.snapshot/1";

/// Encode root-type tagged records, retaining their exact writer schema once.
/// Application format identifies semantics independently of structural layout.
pub fn encode(a: Allocator, format: []const u8, schema: *const s.Schema, records: []const []const u8, budgets: Budgets) ![]u8 {
    if (format.len == 0) return error.BadFormat;
    if (records.len > budgets.max_count) return error.BudgetCount;
    var layouts = try p.LayoutSet.compile(a, schema);
    defer layouts.deinit();
    var record_bytes: std.ArrayList(u8) = .empty;
    defer record_bytes.deinit(a);
    for (records) |record| {
        const bytes = try layouts.toPositioned(a, 0, record, budgets);
        defer a.free(bytes);
        if (bytes.len > std.math.maxInt(u32)) return error.PrefixOverflow;
        if (record_bytes.items.len > budgets.max_message_size or bytes.len + 4 > budgets.max_message_size - record_bytes.items.len) return error.BudgetSize;
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(bytes.len), .little);
        try record_bytes.appendSlice(a, &len);
        try record_bytes.appendSlice(a, bytes);
    }
    // Check the complete extent before allocating the envelope, including headers.
    var size: usize = 0;
    for ([_][]const u8{ profile, format, schema.artifact, record_bytes.items }) |bytes| {
        var n = bytes.len;
        var prefix: usize = 1;
        while (n >= 128) : (n >>= 7) prefix += 1;
        size = std.math.add(usize, size, 1 + prefix) catch return error.BudgetSize;
        size = std.math.add(usize, size, bytes.len) catch return error.BudgetSize;
        if (size > budgets.max_message_size) return error.BudgetSize;
    }
    var writer = Writer.init(a);
    defer writer.deinit();
    try writer.fieldBlob(1, .varint, profile);
    try writer.fieldBlob(2, .varint, format);
    try writer.fieldBlob(3, .varint, schema.artifact);
    try writer.fieldBlob(4, .varint, record_bytes.items);
    const bytes = try writer.finish();
    errdefer a.free(bytes);
    var checked = try Snapshot.open(a, bytes, format, budgets);
    checked.deinit();
    return bytes;
}

pub const Snapshot = struct {
    allocator: Allocator,
    schema: *s.Schema,
    layouts: *p.LayoutSet,
    records: []p.View,

    /// Validates the entire snapshot before exposing any record, including fields
    /// the application does not understand. No partial write-back operation exists.
    pub fn open(a: Allocator, bytes: []const u8, expected_format: []const u8, budgets: Budgets) !Snapshot {
        var reader = try wire.TaggedReader.init(bytes, budgets);
        var fields: [4][]const u8 = undefined;
        var count: usize = 0;
        while (try reader.next()) |field| {
            if (field.id > 4) return error.UnknownField;
            if (field.id != count + 1) return error.RequiredMissing;
            if (field.hint != .len_varint) return error.HintMismatch;
            fields[count] = field.payload;
            count += 1;
        }
        if (count != 4) return error.RequiredMissing;
        if (!std.mem.eql(u8, fields[0], profile)) return error.SnapshotProfile;
        if (expected_format.len == 0 or !std.mem.eql(u8, fields[1], expected_format)) return error.SnapshotFormat;
        const schema = try a.create(s.Schema);
        errdefer a.destroy(schema);
        schema.* = try s.Schema.decode(a, fields[2], .{});
        errdefer schema.deinit();
        const layouts = try a.create(p.LayoutSet);
        errdefer a.destroy(layouts);
        layouts.* = try p.LayoutSet.compile(a, schema);
        errdefer layouts.deinit();
        var views: std.ArrayList(p.View) = .empty;
        errdefer views.deinit(a);
        var elements = s.Elements.init(fields[3], 4, budgets.max_count);
        while (try elements.next()) |record| try views.append(a, try layouts.verify(0, record, budgets));
        return .{ .allocator = a, .schema = schema, .layouts = layouts, .records = try views.toOwnedSlice(a) };
    }
    pub fn deinit(self: *Snapshot) void {
        self.allocator.free(self.records);
        self.layouts.deinit();
        self.allocator.destroy(self.layouts);
        self.schema.deinit();
        self.allocator.destroy(self.schema);
        self.* = undefined;
    }
};
