//! The wire format: Isoform's tagged form, as ../../../specs/schema/viewport.json
//! describes it. See specs/protocol.md §1.3 and ../../../src/protocol/encoding.ts,
//! which gives the same bytes.
//!
//! The tables below give each property its field number. Everything else
//! follows from the types, and a test compares the result with the schema.
//!
//! Elements that look the same share one look, which is sent once and then
//! named by number. So a connection needs one `Encoder` for what it sends and
//! one `Decoder` for what it receives.
const std = @import("std");
const reader = @import("../vendor/isoform/reader.zig");
const writer = @import("../vendor/isoform/writer.zig");
const varint = @import("../vendor/isoform/varint.zig");
const Malformed = @import("../vendor/isoform/errors.zig").Malformed;
const types = @import("types.zig");
const wire = @import("wire.zig");
const CellValue = @import("expr.zig").CellValue;
const CompoundEntry = @import("expr.zig").CompoundEntry;
const RawField = @import("expr.zig").RawField;
const clone = @import("props.zig").clone;
const Allocator = std.mem.Allocator;
const NodeProps = types.NodeProps;
const DataValue = types.DataValue;
const Reader = reader.TaggedReader;
const Writer = writer.TaggedWriter;

/// The same limits as in TypeScript.
const budgets: @import("../vendor/isoform/budgets.zig").Budgets = .{ .max_message_size = 64 << 20 };
const max_value_depth = 64;
pub const max_tree_depth = 256;

pub const EncodeError = error{ UnsupportedMessage, UnsupportedValue, TooDeep, NeedsTree } || @import("../vendor/isoform/errors.zig").EncodeErr || Allocator.Error;
pub const DecodeError = error{ NeedsTree, Missing, WrongForm, NoSuchLook, NoSuchElement, UnknownType, UnsupportedMessage, UnsupportedValue, TooDeep, BadFrame } || Malformed || Allocator.Error;

// ── Messages ───────────────────────────────────────────────────────

/// Every message there is. `types.ProtocolMessage` has those a viewer takes.
pub const WireMessage = union(enum) {
    define: types.DefineMessage,
    tree: types.TreeMessage,
    patch: types.PatchMessage,
    data: types.DataMessage,
    schema: types.SchemaMessage,
    input_msg: types.InputMessage,
    env: types.EnvMessage,
    error_msg: types.ErrorMessage,
    update: types.UpdateMessage,
    subscribe: types.SubscribeMessage,

    /// Convert to `types.ProtocolMessage` for `Viewer.processMessage`, for
    /// the 8 variants it supports. Returns null for `.error_msg`/`.update`
    /// (types.ProtocolMessage has no such variant).
    pub fn asProtocolMessage(self: WireMessage) ?types.ProtocolMessage {
        return switch (self) {
            .define => |m| .{ .define = m },
            .tree => |m| .{ .tree = m },
            .patch => |m| .{ .patch = m },
            .data => |m| .{ .data = m },
            .schema => |m| .{ .schema = m },
            .input_msg => |m| .{ .input_msg = m },
            .env => |m| .{ .env = m },
            .subscribe => |m| .{ .subscribe = m },
            .error_msg, .update => null,
        };
    }

    pub fn fromProtocolMessage(msg: types.ProtocolMessage) WireMessage {
        return switch (msg) {
            .define => |m| .{ .define = m },
            .tree => |m| .{ .tree = m },
            .patch => |m| .{ .patch = m },
            .data => |m| .{ .data = m },
            .schema => |m| .{ .schema = m },
            .input_msg => |m| .{ .input_msg = m },
            .env => |m| .{ .env = m },
            .subscribe => |m| .{ .subscribe = m },
        };
    }

    pub fn messageType(self: WireMessage) types.MessageType {
        return switch (self) {
            .define => .define,
            .tree => .tree,
            .patch => .patch,
            .data => .data,
            .schema => .schema,
            .input_msg => .input,
            .env => .env,
            .error_msg => .error_msg,
            .update => .update,
            .subscribe => .subscribe,
        };
    }
};

// ── Fields ─────────────────────────────────────────────────────────

/// `tag` picks one kind of value of a property that takes several.
const Entry = struct {
    id: u32,
    prop: []const u8,
    tag: ?[]const u8 = null,
    /// A message without it is an error.
    req: bool = false,
    /// Absent if it has its default value, or is empty.
    omit: bool = false,
    /// How a list gives the size of each item.
    prefix: writer.ListItemPrefix = .varint,
    /// What the schema calls it, if not by the property's name.
    name: ?[]const u8 = null,
};

const look_fields = [_]Entry{
    .{ .id = 1, .prop = "direction" },
    .{ .id = 2, .prop = "align" },
    .{ .id = 3, .prop = "justify" },
    .{ .id = 4, .prop = "gap" },
    .{ .id = 5, .prop = "padding" },
    .{ .id = 6, .prop = "background", .tag = "slot" },
    .{ .id = 7, .prop = "color", .tag = "slot" },
    .{ .id = 8, .prop = "background", .tag = "literal" },
    .{ .id = 9, .prop = "color", .tag = "literal" },
    .{ .id = 10, .prop = "size" },
    .{ .id = 11, .prop = "weight" },
    .{ .id = 12, .prop = "width", .tag = "number" },
    .{ .id = 13, .prop = "height", .tag = "number" },
    .{ .id = 14, .prop = "flex" },
    .{ .id = 15, .prop = "border_radius" },
    .{ .id = 16, .prop = "border" },
    .{ .id = 17, .prop = "shadow" },
    .{ .id = 18, .prop = "face" },
    .{ .id = 19, .prop = "wrap" },
    .{ .id = 20, .prop = "min_width" },
    .{ .id = 21, .prop = "min_height" },
    .{ .id = 22, .prop = "max_width" },
    .{ .id = 23, .prop = "max_height" },
    .{ .id = 24, .prop = "decoration" },
    .{ .id = 25, .prop = "text_align" },
    .{ .id = 26, .prop = "text_overflow" },
    .{ .id = 27, .prop = "min_text_size" },
    .{ .id = 28, .prop = "line_height" },
    .{ .id = 29, .prop = "italic" },
    .{ .id = 30, .prop = "width", .tag = "string" },
    .{ .id = 31, .prop = "height", .tag = "string" },
    .{ .id = 32, .prop = "fit" },
    .{ .id = 33, .prop = "cursor" },
    .{ .id = 34, .prop = "pose" },
    .{ .id = 35, .prop = "transition" },
    .{ .id = 36, .prop = "enter" },
    .{ .id = 37, .prop = "exit" },
    .{ .id = 38, .prop = "corners" },
    .{ .id = 39, .prop = "effect" },
};

/// Properties of one element, which it does not share.
const own_fields = [_]Entry{
    .{ .id = 1, .prop = "content" },
    .{ .id = 2, .prop = "name" },
    .{ .id = 3, .prop = "value" },
    .{ .id = 4, .prop = "states", .prefix = .fixed1 },
    .{ .id = 5, .prop = "role" },
    .{ .id = 6, .prop = "interactive" },
    .{ .id = 7, .prop = "picture", .tag = "icon" },
    .{ .id = 8, .prop = "picture", .tag = "slot" },
    .{ .id = 9, .prop = "action" },
    .{ .id = 10, .prop = "description" },
    .{ .id = 11, .prop = "tab_index" },
    .{ .id = 12, .prop = "scroll_top" },
    .{ .id = 13, .prop = "scroll_left" },
    .{ .id = 14, .prop = "runs" },
    .{ .id = 15, .prop = "flags" },
    .{ .id = 16, .prop = "placeholder" },
    .{ .id = 17, .prop = "layer" },
    .{ .id = 18, .prop = "input_mode" },
    .{ .id = 19, .prop = "place" },
    .{ .id = 20, .prop = "style" },
    .{ .id = 21, .prop = "max_length" },
    .{ .id = 22, .prop = "collection" },
    .{ .id = 23, .prop = "range" },
    .{ .id = 24, .prop = "rules", .prefix = .fixed1 },
    .{ .id = 25, .prop = "text_alt" },
    .{ .id = 26, .prop = "extent" },
    .{ .id = 27, .prop = "schema" },
    .{ .id = 28, .prop = "source" },
    .{ .id = 29, .prop = "shape" },
    .{ .id = 30, .prop = "scroll_left_with" },
    .{ .id = 31, .prop = "scroll_top_with" },
};

const SplitRange = @typeInfo(@FieldType(types.ValueRange, "split")).optional.child;

/// The message a struct travels as.
fn fieldsOf(comptime T: type) []const Entry {
    return comptime switch (T) {
        types.BorderStyle => &[_]Entry{
            .{ .id = 1, .prop = "width" },
            .{ .id = 2, .prop = "color", .tag = "literal" },
            .{ .id = 3, .prop = "color", .tag = "slot" },
        },
        types.ShadowStyle => &[_]Entry{
            .{ .id = 1, .prop = "x", .req = true },
            .{ .id = 2, .prop = "y", .req = true },
            .{ .id = 3, .prop = "blur", .req = true },
            .{ .id = 4, .prop = "color", .tag = "literal" },
            .{ .id = 5, .prop = "color", .tag = "slot" },
        },
        types.Effect => &[_]Entry{
            .{ .id = 1, .prop = "slot", .req = true },
            .{ .id = 2, .prop = "on", .omit = true },
            .{ .id = 3, .prop = "values", .omit = true },
        },
        types.TextRun => &[_]Entry{
            .{ .id = 1, .prop = "text", .req = true },
            .{ .id = 2, .prop = "color", .tag = "literal" },
            .{ .id = 3, .prop = "color", .tag = "slot" },
            .{ .id = 4, .prop = "weight" },
            .{ .id = 5, .prop = "italic" },
            .{ .id = 6, .prop = "decoration" },
        },
        types.CollectionInfo => &[_]Entry{
            .{ .id = 1, .prop = "rows", .omit = true },
            .{ .id = 2, .prop = "columns", .omit = true },
            .{ .id = 3, .prop = "row", .omit = true },
            .{ .id = 4, .prop = "column", .omit = true },
            .{ .id = 5, .prop = "level", .omit = true },
            .{ .id = 6, .prop = "position", .omit = true },
            .{ .id = 7, .prop = "size", .omit = true },
            .{ .id = 8, .prop = "active", .omit = true },
            .{ .id = 9, .prop = "controls", .omit = true },
            .{ .id = 10, .prop = "sort", .omit = true },
            .{ .id = 11, .prop = "branch", .omit = true },
        },
        types.ValueRange => &[_]Entry{
            .{ .id = 1, .prop = "min", .req = true },
            .{ .id = 2, .prop = "max", .req = true },
            .{ .id = 3, .prop = "step", .req = true },
            .{ .id = 4, .prop = "value", .req = true },
            .{ .id = 5, .prop = "split" },
        },
        SplitRange => &[_]Entry{
            .{ .id = 1, .prop = "track", .req = true },
            .{ .id = 2, .prop = "stacked", .req = true },
        },
        types.SizeRule => &[_]Entry{
            .{ .id = 1, .prop = "axis", .req = true },
            .{ .id = 2, .prop = "bound", .req = true },
            .{ .id = 3, .prop = "source", .tag = "units" },
            .{ .id = 4, .prop = "source", .tag = "natural_of" },
            .{ .id = 5, .prop = "source", .tag = "width_of" },
            .{ .id = 6, .prop = "source", .tag = "height_of" },
            .{ .id = 7, .prop = "scale", .req = true },
            .{ .id = 8, .prop = "add", .req = true },
        },
        types.Extent => &[_]Entry{
            .{ .id = 1, .prop = "width", .req = true },
            .{ .id = 2, .prop = "height", .req = true },
            .{ .id = 3, .prop = "x", .req = true },
            .{ .id = 4, .prop = "y", .req = true },
        },
        types.Pose => &[_]Entry{
            .{ .id = 1, .prop = "opacity", .omit = true },
            .{ .id = 2, .prop = "x", .omit = true },
            .{ .id = 3, .prop = "y", .omit = true },
            .{ .id = 4, .prop = "scale", .omit = true },
        },
        types.Transition => &[_]Entry{
            .{ .id = 1, .prop = "duration", .req = true },
            .{ .id = 2, .prop = "delay", .omit = true },
            .{ .id = 3, .prop = "easing", .omit = true },
            .{ .id = 4, .prop = "glide", .omit = true },
        },
        types.Shape => &[_]Entry{
            .{ .id = 1, .prop = "points", .omit = true },
            .{ .id = 2, .prop = "steps", .omit = true },
            .{ .id = 3, .prop = "width", .omit = true },
            .{ .id = 4, .prop = "height", .omit = true },
        },
        types.Place => &[_]Entry{
            .{ .id = 1, .prop = "side", .omit = true },
            .{ .id = 2, .prop = "align", .omit = true },
            .{ .id = 3, .prop = "align_y", .omit = true },
            .{ .id = 4, .prop = "gap", .omit = true },
            .{ .id = 5, .prop = "anchor" },
            .{ .id = 6, .prop = "x" },
            .{ .id = 7, .prop = "y" },
        },
        types.DataMessage => &[_]Entry{
            .{ .id = 1, .prop = "schema_ref", .name = "schema" },
            .{ .id = 2, .prop = "row", .omit = true },
            .{ .id = 3, .prop = "row_keys", .name = "names" },
        },
        types.SchemaMessage => &[_]Entry{
            .{ .id = 1, .prop = "slot", .req = true },
            .{ .id = 2, .prop = "columns", .omit = true },
        },
        types.SchemaColumn => &[_]Entry{
            .{ .id = 1, .prop = "id", .req = true },
            .{ .id = 2, .prop = "name", .req = true },
            .{ .id = 3, .prop = "col_type", .req = true, .name = "type" },
            .{ .id = 4, .prop = "unit" },
            .{ .id = 5, .prop = "format" },
        },
        types.EnvInfo => &[_]Entry{
            .{ .id = 1, .prop = "viewport_version", .req = true },
            .{ .id = 2, .prop = "size_unit" },
            .{ .id = 3, .prop = "display_width", .req = true },
            .{ .id = 4, .prop = "display_height", .req = true },
            .{ .id = 5, .prop = "pixel_density", .req = true },
            .{ .id = 6, .prop = "physical_width_mm" },
            .{ .id = 7, .prop = "physical_height_mm" },
            .{ .id = 8, .prop = "gpu", .req = true },
            .{ .id = 9, .prop = "gpu_api" },
            .{ .id = 10, .prop = "color_depth", .req = true },
            .{ .id = 11, .prop = "video_decode", .prefix = .fixed1 },
            .{ .id = 12, .prop = "remote", .req = true },
            .{ .id = 13, .prop = "latency_ms", .req = true },
            .{ .id = 14, .prop = "text_metrics" },
        },
        types.ErrorMessage => &[_]Entry{
            .{ .id = 1, .prop = "code", .req = true },
            .{ .id = 2, .prop = "message", .req = true },
            .{ .id = 3, .prop = "slot" },
            .{ .id = 4, .prop = "node" },
        },
        types.UpdateMessage => &[_]Entry{
            .{ .id = 1, .prop = "updates", .omit = true },
        },
        types.CellUpdateWire => &[_]Entry{
            .{ .id = 1, .prop = "slot", .req = true },
            .{ .id = 2, .prop = "value", .req = true },
            .{ .id = 3, .prop = "seq", .req = true },
            .{ .id = 4, .prop = "attach", .omit = true },
        },
        types.AttachEntryWire => &[_]Entry{
            .{ .id = 1, .prop = "slot", .req = true },
            .{ .id = 2, .prop = "value", .req = true },
        },
        types.SubscribeMessage => &[_]Entry{
            .{ .id = 1, .prop = "subscriptions", .omit = true },
            .{ .id = 2, .prop = "unsubscribe", .omit = true },
        },
        types.CellSubscription => &[_]Entry{
            .{ .id = 1, .prop = "slot", .req = true },
            .{ .id = 2, .prop = "max_rate_hz" },
            .{ .id = 3, .prop = "debounce_ms" },
            .{ .id = 4, .prop = "coalesce", .omit = true },
            .{ .id = 5, .prop = "attach", .omit = true },
        },
        else => @compileError("no message for " ++ @typeName(T)),
    };
}

/// The integer that a value of fixed size travels as, or null.
fn Bits(comptime T: type) ?type {
    if (T == types.FontWeight) return u16;
    return switch (@typeInfo(T)) {
        .bool, .@"enum" => u8,
        .int, .float => std.meta.Int(.unsigned, @bitSizeOf(T)),
        .@"struct" => |s| s.backing_integer,
        else => null,
    };
}

fn isSlice(comptime T: type) bool {
    return @typeInfo(T) == .pointer;
}

/// Whether lists of these have no sizes in between.
fn Fixed(comptime T: type) bool {
    return T == f32 or @typeInfo(T) == .@"enum";
}

/// In the key of an unknown property: it belongs to the element, not its look.
const own_bit = 1 << 31;

// ── Encoding ───────────────────────────────────────────────────────

fn put(w: *Writer, comptime e: Entry, v: anytype) EncodeError!void {
    const T = @TypeOf(v);
    if (comptime Bits(T)) |B| {
        const bits: B = switch (@typeInfo(T)) {
            .bool => @intFromBool(v),
            .@"enum" => @intCast(@intFromEnum(v)),
            else => @bitCast(v),
        };
        return w.fieldFixed(e.id, std.mem.asBytes(&std.mem.nativeToLittle(B, bits)));
    }
    if (T == []const u8) return w.fieldBlob(e.id, .varint, v);
    if (T == types.Spacing) return w.fieldBlob(e.id, .varint, switch (v) {
        .uniform => |n| std.mem.asBytes(&n),
        inline else => |list| std.mem.asBytes(&list),
    });
    if (comptime isSlice(T) and Fixed(std.meta.Child(T))) return w.fieldBlob(e.id, .varint, std.mem.sliceAsBytes(v));
    if (comptime isSlice(T)) {
        try w.beginList(e.id, .varint);
        for (v) |item| switch (@TypeOf(item)) {
            u32 => try w.itemVarint(4, item),
            []const u8 => try w.itemBlob(e.prefix, item),
            else => {
                try w.beginItem(e.prefix);
                try content(w, item);
                try w.endItem();
            },
        };
        return w.endList();
    }
    try w.beginBlob(e.id, .varint);
    try content(w, v);
    try w.endBlob();
}

/// Write everything in a message.
fn content(w: *Writer, value: anytype) EncodeError!void {
    const T = @TypeOf(value);
    if (T == CellValue or T == DataValue) return putValue(w, value, 1);
    return putFields(w, comptime fieldsOf(T), value, &.{}, 0);
}

/// Write the properties of `value` that are in `entries`, and between them
/// those of `unknown` whose key has the same `bit`.
fn putFields(w: *Writer, comptime entries: []const Entry, value: anytype, unknown: []const types.UnknownProp, bit: u32) EncodeError!void {
    @setEvalBranchQuota(10_000);
    var pass: Unknown = .{ .left = unknown, .bit = bit };
    inline for (entries) |e| {
        const v = @field(value, e.prop);
        const T = @TypeOf(v);
        const set = if (@typeInfo(T) == .optional) v else @as(?T, v);
        if (set) |x| {
            const skip = if (!e.omit) false else if (comptime isSlice(T)) v.len == 0 else std.meta.eql(v, comptime std.meta.fieldInfo(@TypeOf(value), @field(std.meta.FieldEnum(@TypeOf(value)), e.prop)).defaultValue().?);
            const mine = if (e.tag) |tag| x == @field(std.meta.Tag(@TypeOf(x)), tag) else true;
            if (mine and !skip) {
                if (unknown.len > 0) try pass.until(w, e.id);
                try put(w, e, if (e.tag) |tag| @field(x, tag) else x);
            }
        }
    }
    if (unknown.len > 0) try pass.until(w, std.math.maxInt(u32));
}

/// Properties from a newer version, in the order of their numbers.
const Unknown = struct {
    left: []const types.UnknownProp,
    bit: u32,

    /// Write those before `id`. One with the same number has been replaced.
    fn until(self: *Unknown, w: *Writer, id: u32) EncodeError!void {
        while (self.left.len > 0) : (self.left = self.left[1..]) {
            const p = self.left[0];
            if (p.key & own_bit != self.bit) continue;
            const number = p.key & ~@as(u32, own_bit);
            if (number > id) return;
            if (number == id) continue;
            var r = Reader.init(p.raw, budgets) catch return error.UnsupportedValue;
            const f = (r.next() catch null) orelse return error.UnsupportedValue;
            try switch (f.hint) {
                .fix1, .fix2, .fix4, .fix8 => w.fieldFixed(f.id, f.payload),
                .len_varint => w.fieldBlob(f.id, .varint, f.payload),
                .len_u16 => w.fieldBlob(f.id, .u16, f.payload),
                .len_u32 => w.fieldBlob(f.id, .u32, f.payload),
            };
        }
    }
};

fn putNodeProps(w: *Writer, comptime part: enum { look, own }, p: *const NodeProps) EncodeError!void {
    return putFields(w, if (part == .look) &look_fields else &own_fields, p.*, p.unknown_props orelse &.{}, if (part == .look) 0 else own_bit);
}

/// The message Value: data of any shape.
fn putValue(w: *Writer, value: anytype, depth: u32) EncodeError!void {
    if (depth > max_value_depth) return error.TooDeep;
    if (@TypeOf(value) == DataValue) return switch (value) {
        .null_val => {},
        .boolean => |b| w.fieldFixed(1, &.{@intFromBool(b)}),
        .int => |n| putInteger(w, n),
        .uint => |n| if (std.math.cast(i64, n)) |small| putInteger(w, small) else w.fieldFixed(3, std.mem.asBytes(&std.mem.nativeToLittle(u64, n))),
        .float => |n| putNumber(w, n),
        .string => |s| w.fieldBlob(5, .varint, s),
    };
    switch (value) {
        .boolean => |b| try w.fieldFixed(1, &.{@intFromBool(b)}),
        .number => |n| try putNumber(w, n),
        .string => |s| try w.fieldBlob(5, .varint, s),
        .expr => |x| {
            try w.beginList(6, .varint);
            try w.beginItem(.varint);
            try w.fieldBlob(5, .varint, x.op);
            try w.endItem();
            for (x.args) |arg| {
                try w.beginItem(.varint);
                try putValue(w, arg, depth + 1);
                try w.endItem();
            }
            try w.endList();
        },
        .compound => |x| {
            // {states: {...}}
            try w.beginList(7, .varint);
            try w.beginItem(.varint);
            try w.fieldBlob(1, .varint, "states");
            try w.beginBlob(2, .varint);
            try w.beginList(7, .varint);
            for (x.entries) |entry| {
                try w.beginItem(.varint);
                try w.fieldBlob(1, .varint, entry.state);
                try w.beginBlob(2, .varint);
                try putValue(w, entry.value, depth + 2);
                try w.endBlob();
                try w.endItem();
            }
            try w.endList();
            try w.endBlob();
            try w.endItem();
            try w.endList();
        },
        // What a viewer writes to a cell: a map of plain values.
        .raw => |x| {
            try w.beginList(7, .varint);
            for (x.fields) |f| {
                try w.beginItem(.varint);
                try w.fieldBlob(1, .varint, f.key);
                try w.beginBlob(2, .varint);
                switch (f.value) {
                    .null_val => {},
                    .boolean => |b| try w.fieldFixed(1, &.{@intFromBool(b)}),
                    .number => |n| try putNumber(w, n),
                    .string => |s| try w.fieldBlob(5, .varint, s),
                }
                try w.endBlob();
                try w.endItem();
            }
            try w.endList();
        },
    }
}

/// Whole numbers have only one form.
fn putNumber(w: *Writer, n: f64) EncodeError!void {
    if (@floor(n) == n and @abs(n) < 1 << 53) return putInteger(w, @intFromFloat(n));
    const bits: u64 = @bitCast(n);
    try w.fieldFixed(4, std.mem.asBytes(&std.mem.nativeToLittle(u64, bits)));
}

fn putInteger(w: *Writer, n: i64) EncodeError!void {
    try w.beginList(2, .varint);
    try w.itemZigzag(8, @bitCast(n));
    try w.endList();
}

/// What one side of a connection sends. Remembers the looks sent.
pub const Encoder = struct {
    looks: std.StringHashMapUnmanaged(u32) = .empty,
    /// Holds the keys of `looks`.
    arena: std.heap.ArenaAllocator,
    /// The look being written, in the allocator of the current message.
    scratch: std.ArrayList(u8) = .empty,
    /// A message failed half way, so the other side may lack looks.
    needs_tree: bool = false,

    pub fn init(gpa: Allocator) Encoder {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Encoder) void {
        self.arena.deinit();
    }

    /// A header and the message. The caller owns it.
    pub fn frame(self: *Encoder, gpa: Allocator, msg: WireMessage, session: u64, seq: u64) EncodeError![]u8 {
        var work: std.heap.ArenaAllocator = .init(gpa);
        defer work.deinit();
        return wire.encodeFrame(gpa, msg.messageType(), try self.encode(work.allocator(), msg), session, seq);
    }

    /// The message without a header. `a` should be an arena.
    pub fn encode(self: *Encoder, a: Allocator, msg: WireMessage) EncodeError![]const u8 {
        var w: Writer = .init(a);
        switch (msg) {
            .tree => |m| return self.tree(a, &m.root),
            .patch => |m| return self.patch(a, m),
            .define => |m| {
                try w.fieldFixed(1, std.mem.asBytes(&std.mem.nativeToLittle(u32, m.slot)));
                // Viewers and apps in Zig know no other kind.
                if (m.value != .cell) return error.UnsupportedMessage;
                try w.beginBlob(2, .varint);
                try putValue(&w, m.value.cell, 1);
                try w.endBlob();
            },
            .env => |m| try content(&w, m.env_info),
            .input_msg => return error.UnsupportedMessage,
            inline .data, .schema, .error_msg, .update, .subscribe => |m| try content(&w, m),
        }
        return w.list.items;
    }

    /// The lists of a tree or patch, each being written by itself. Fields 1 to 7.
    const Columns = struct {
        w: [7]Writer,

        fn init(a: Allocator) EncodeError!Columns {
            var self: Columns = .{ .w = @splat(.init(a)) };
            for (&self.w, 1..) |*w, id| try w.beginList(@intCast(id), .varint);
            return self;
        }

        /// The lists that have items, one after the other.
        fn finish(self: *Columns, a: Allocator) EncodeError![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (&self.w) |*w| {
                // A field's number and size take a byte each until the list is closed.
                if (w.list.items.len == 2) continue;
                try w.endList();
                try out.appendSlice(a, w.list.items);
            }
            return out.items;
        }
    };

    fn tree(self: *Encoder, a: Allocator, root: *const types.VNode) EncodeError![]const u8 {
        self.needs_tree = true;
        self.looks = .empty;
        self.scratch = .empty;
        _ = self.arena.reset(.retain_capacity);
        var out: Columns = try .init(a);
        var expected: u32 = 0;
        try self.add(a, &out, &expected, root, 1);
        const bytes = try out.finish(a);
        self.needs_tree = false;
        return bytes;
    }

    fn patch(self: *Encoder, a: Allocator, m: types.PatchMessage) EncodeError![]const u8 {
        if (self.needs_tree) return error.NeedsTree;
        errdefer self.needs_tree = true;
        self.scratch = .empty;
        var out: Columns = try .init(a);
        var expected: u32 = 0;
        const w = &out.w[6];
        for (m.ops) |*op| {
            try w.beginItem(.varint);
            try put(w, .{ .id = 1, .prop = "" }, op.target);
            if (op.set) |*set| {
                inline for (.{ .look, .own }, 2..) |part, id| {
                    var inner: Writer = .init(a);
                    try putNodeProps(&inner, part, set);
                    if (inner.list.items.len > 0) try w.fieldBlob(id, .varint, inner.list.items);
                }
            }
            if (op.children_insert) |*c| {
                try put(w, .{ .id = 4, .prop = "" }, c.index);
                try self.add(a, &out, &expected, &c.node, 1);
            }
            if (op.children_remove) |c| try put(w, .{ .id = 5, .prop = "" }, c.index);
            if (op.children_move) |c| {
                try put(w, .{ .id = 6, .prop = "" }, c.from);
                try put(w, .{ .id = 7, .prop = "" }, c.to);
            }
            if (op.remove) try put(w, .{ .id = 8, .prop = "" }, true);
            if (op.replace) |*node| {
                try put(w, .{ .id = 9, .prop = "" }, true);
                try self.add(a, &out, &expected, node, 1);
            }
            if (op.transition_ref) |ref| try put(w, .{ .id = 10, .prop = "" }, ref);
            try w.endItem();
        }
        const lists = try out.finish(a);
        const seq = m.answers orelse return lists;
        var last: Writer = .init(a);
        try put(&last, .{ .id = 8, .prop = "" }, seq);
        return std.mem.concat(a, u8, &.{ lists, last.list.items });
    }

    fn add(self: *Encoder, a: Allocator, out: *Columns, expected: *u32, node: *const types.VNode, depth: u32) EncodeError!void {
        if (depth > max_tree_depth) return error.TooDeep;
        self.scratch.clearRetainingCapacity();
        var w: Writer = .init(a);
        w.list = self.scratch;
        try putNodeProps(&w, .look, &node.props);
        self.scratch = w.list;
        const look = w.list.items;
        var shown: u32 = 0;
        if (look.len > 0) {
            const known = try self.looks.getOrPut(self.arena.allocator(), look);
            if (!known.found_existing) {
                known.key_ptr.* = try self.arena.allocator().dupe(u8, look);
                known.value_ptr.* = self.looks.count();
                try out.w[0].itemBlob(.varint, look);
            }
            shown = known.value_ptr.*;
        }
        try out.w[1].itemZigzag(4, node.id -% expected.*);
        expected.* = node.id +% 1;
        try out.w[2].itemFixed(&.{@intFromEnum(node.node_type)});
        try out.w[3].itemVarint(4, shown);
        try out.w[4].itemVarint(4, node.children.len);
        try out.w[5].beginItem(.varint);
        try putNodeProps(&out.w[5], .own, &node.props);
        try out.w[5].endItem();
        for (node.children) |*child| try self.add(a, out, expected, child, depth + 1);
    }
};

// ── Decoding ───────────────────────────────────────────────────────

fn get(comptime T: type, comptime e: Entry, a: Allocator, field: reader.Field) DecodeError!?T {
    const bytes = field.payload;
    if (comptime Bits(T)) |B| {
        if (field.hint != comptime @field(reader.WireHint, std.fmt.comptimePrint("fix{d}", .{@sizeOf(B)}))) return error.WrongForm;
        const bits = std.mem.readInt(B, bytes[0..@sizeOf(B)], .little);
        return switch (@typeInfo(T)) {
            .bool => bits != 0,
            // A name this build does not know leaves the property unset.
            .@"enum" => std.enums.fromInt(T, bits),
            else => @bitCast(bits),
        };
    }
    if (field.hint != .len_varint) return error.WrongForm;
    if (T == types.Spacing) return switch (bytes.len) {
        4 => .{ .uniform = float(bytes[0..4]) },
        8 => .{ .axis = .{ float(bytes[0..4]), float(bytes[4..8]) } },
        16 => .{ .sides = .{ float(bytes[0..4]), float(bytes[4..8]), float(bytes[8..12]), float(bytes[12..16]) } },
        else => error.WrongForm,
    };
    if (T != []const u8 and comptime isSlice(T)) {
        const Item = std.meta.Child(T);
        var out: std.ArrayList(Item) = .empty;
        if (comptime Fixed(Item)) {
            if (bytes.len % @sizeOf(Item) != 0) return error.WrongForm;
            const items = try a.alloc(Item, bytes.len / @sizeOf(Item));
            for (items, 0..) |*item, i| {
                // One unknown step changes the meaning of all that follow.
                item.* = if (Item == f32) float(bytes[i * 4 ..][0..4]) else std.enums.fromInt(Item, bytes[i]) orelse return null;
            }
            return items;
        } else if (Item == u32) {
            var it: Numbers = .{ .bytes = bytes };
            while (it.bytes.len > 0) try out.append(a, try it.next());
        } else {
            var it: Items = .{ .bytes = bytes, .prefix = e.prefix };
            while (try it.next()) |item| try out.append(a, try read(Item, a, item));
        }
        return out.items;
    }
    return try read(T, a, bytes);
}

fn utf8(bytes: []const u8) DecodeError![]const u8 {
    return if (std.unicode.utf8ValidateSlice(bytes)) bytes else error.WrongForm;
}

fn float(b: *const [4]u8) f32 {
    return @bitCast(std.mem.readInt(u32, b, .little));
}

const Items = struct {
    bytes: []const u8,
    prefix: writer.ListItemPrefix = .varint,

    fn next(self: *Items) DecodeError!?[]const u8 {
        if (self.bytes.len == 0) return null;
        const size: varint.Decoded = switch (self.prefix) {
            else => .{ .value = self.bytes[0], .len = 1 },
            .varint => try varint.decodeLength(self.bytes),
        };
        const rest = self.bytes[size.len..];
        if (size.value > rest.len) return error.Truncated;
        const n: usize = @intCast(size.value);
        self.bytes = rest[n..];
        return rest[0..n];
    }
};

/// A list of 32-bit numbers, packed as varints.
const Numbers = struct {
    bytes: []const u8 = &.{},

    /// The list must have another one.
    fn next(self: *Numbers) DecodeError!u32 {
        // Most are under 128.
        if (self.bytes.len > 0 and self.bytes[0] < 0x80) {
            defer self.bytes = self.bytes[1..];
            return self.bytes[0];
        }
        const n = try varint.decodeHeader(self.bytes);
        self.bytes = self.bytes[n.len..];
        return n.value;
    }
};

/// Set the property that `field` holds. False if the value is not known here.
fn assign(comptime e: Entry, a: Allocator, out: anytype, field: reader.Field) DecodeError!bool {
    const F = @FieldType(std.meta.Child(@TypeOf(out)), e.prop);
    const V = if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F;
    if (e.tag) |tag| {
        @field(out, e.prop) = @unionInit(V, tag, try get(@FieldType(V, tag), e, a, field) orelse return false);
    } else @field(out, e.prop) = try get(V, e, a, field) orelse return false;
    return true;
}

fn read(comptime T: type, a: Allocator, bytes: []const u8) DecodeError!T {
    if (T == []const u8) return utf8(bytes);
    if (T == CellValue or T == DataValue) return readValue(T, a, bytes, 1);
    const entries = comptime fieldsOf(T);
    var out: T = undefined;
    inline for (std.meta.fields(T)) |f| if (f.defaultValue()) |v| {
        @field(out, f.name) = v;
    } else if (comptime isSlice(f.type)) {
        @field(out, f.name) = &.{};
    };
    comptime var needed: u64 = 0;
    comptime for (entries) |e| if (e.req) {
        needed |= 1 << e.id;
    };
    var seen: u64 = 0;
    var r = try Reader.init(bytes, budgets);
    while (try r.next()) |field| switch (field.id) {
        inline 1...entries.len => |id| {
            if (try assign(entries[id - 1], a, &out, field)) seen |= 1 << id;
        },
        else => {},
    };
    if (seen & needed != needed) return error.Missing;
    // One of the kinds of source.
    if (T == types.SizeRule and seen & 0b111_1000 == 0) return error.Missing;
    if (T == types.DataMessage) if (out.row_keys) |keys| if (keys.len != out.row.len) return error.WrongForm;
    return out;
}

/// Set the properties that `bytes` holds, and keep those not known here.
fn readNodeProps(a: Allocator, comptime entries: []const Entry, bit: u32, bytes: []const u8, p: *NodeProps) DecodeError!void {
    var unknown: std.ArrayList(types.UnknownProp) = .empty;
    var r = try Reader.init(bytes, budgets);
    while (true) {
        const start = r.pos;
        const field = try r.next() orelse break;
        const known = switch (field.id) {
            inline 1...entries.len => |id| try assign(entries[id - 1], a, p, field),
            else => false,
        };
        if (!known) try unknown.append(a, .{ .key = field.id | bit, .raw = bytes[start..r.pos] });
    }
    if (unknown.items.len > 0) {
        if (p.unknown_props) |before| try unknown.insertSlice(a, 0, before);
        p.unknown_props = unknown.items;
    }
}

fn readValue(comptime T: type, a: Allocator, bytes: []const u8, depth: u32) DecodeError!T {
    if (depth > max_value_depth) return error.TooDeep;
    var r = try Reader.init(bytes, budgets);
    const field = try r.next() orelse return if (T == DataValue) .null_val else error.UnsupportedValue;
    if (try r.next() != null) return error.WrongForm;
    const form: reader.WireHint = switch (field.id) {
        1 => .fix1,
        3, 4 => .fix8,
        else => .len_varint,
    };
    if (field.hint != form) return error.WrongForm;
    switch (field.id) {
        1 => return .{ .boolean = field.payload[0] != 0 },
        2 => {
            const n = try varint.decodeLength(field.payload);
            if (n.len != field.payload.len) return error.WrongForm;
            const int: i64 = @bitCast(varint.zigzagDecode(n.value, 8));
            if (T == CellValue) return .{ .number = @floatFromInt(int) };
            return if (int >= 0) .{ .uint = @intCast(int) } else .{ .int = int };
        },
        3 => {
            const n = std.mem.readInt(u64, field.payload[0..8], .little);
            return if (T == CellValue) .{ .number = @floatFromInt(n) } else .{ .uint = n };
        },
        4 => {
            const n: f64 = @bitCast(std.mem.readInt(u64, field.payload[0..8], .little));
            if (@floor(n) == n and @abs(n) < 1 << 53) return error.WrongForm;
            return if (T == CellValue) .{ .number = n } else .{ .float = n };
        },
        5 => return .{ .string = try utf8(field.payload) },
        else => {},
    }
    if (T == DataValue) return error.UnsupportedValue;
    if (field.id == 6) {
        // An expression: its name, then the arguments.
        var it: Items = .{ .bytes = field.payload };
        const op = try readValue(CellValue, a, try it.next() orelse return error.UnsupportedValue, depth + 1);
        if (op != .string) return error.UnsupportedValue;
        var args: std.ArrayList(CellValue) = .empty;
        while (try it.next()) |item| try args.append(a, try readValue(CellValue, a, item, depth + 1));
        return .{ .expr = .{ .op = op.string, .args = args.items } };
    }
    if (field.id != 7) return error.UnsupportedValue;
    var pairs: std.ArrayList(Pair) = .empty;
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var it: Items = .{ .bytes = field.payload };
    while (try it.next()) |item| {
        const entry = try readEntry(item);
        if ((try names.getOrPut(a, entry.key)).found_existing) return error.WrongForm;
        try pairs.append(a, entry);
    }
    // {states: {...}} is a compound value. Any other map of plain values is
    // what a viewer wrote to a cell.
    if (pairs.items.len == 1 and std.mem.eql(u8, pairs.items[0].key, "states")) {
        var inner = try Reader.init(pairs.items[0].value, budgets);
        const map = try inner.next();
        if (map != null and map.?.id == 7) {
            if (try inner.next() != null) return error.UnsupportedValue;
            if (map.?.hint != .len_varint) return error.WrongForm;
            return readStates(a, map.?.payload, depth);
        }
    }
    const fields = try a.alloc(RawField, pairs.items.len);
    for (fields, pairs.items) |*to, pair| to.* = .{ .key = pair.key, .value = switch (try readScalar(a, pair.value, depth + 1)) {
        .number => |n| .{ .number = n },
        .string => |s| .{ .string = s },
        .boolean => |b| .{ .boolean = b },
        .none => .null_val,
    } };
    return .{ .raw = .{ .fields = fields } };
}

fn readScalar(a: Allocator, bytes: []const u8, depth: u32) DecodeError!union(enum) { number: f64, string: []const u8, boolean: bool, none } {
    var r = try Reader.init(bytes, budgets);
    if (try r.next() == null) return .none;
    return switch (try readValue(CellValue, a, bytes, depth)) {
        .number => |n| .{ .number = n },
        .string => |s| .{ .string = s },
        .boolean => |b| .{ .boolean = b },
        else => error.UnsupportedValue,
    };
}

fn readStates(a: Allocator, bytes: []const u8, depth: u32) DecodeError!CellValue {
    var entries: std.ArrayList(CompoundEntry) = .empty;
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var it: Items = .{ .bytes = bytes };
    while (try it.next()) |item| {
        const entry = try readEntry(item);
        if ((try names.getOrPut(a, entry.key)).found_existing) return error.WrongForm;
        try entries.append(a, .{ .state = entry.key, .value = try readValue(CellValue, a, entry.value, depth + 2) });
    }
    return .{ .compound = .{ .entries = entries.items } };
}

const Pair = struct { key: []const u8, value: []const u8 };

fn readEntry(bytes: []const u8) DecodeError!Pair {
    var r = try Reader.init(bytes, budgets);
    const key = try r.next() orelse return error.Missing;
    const value = try r.next() orelse return error.Missing;
    if (key.id != 1 or value.id != 2) return error.Missing;
    if (key.hint != .len_varint or value.hint != .len_varint) return error.WrongForm;
    return .{ .key = try utf8(key.payload), .value = value.payload };
}

pub const Frame = struct { header: types.FrameHeader, message: WireMessage };

/// What one side of a connection receives. Keeps the looks received.
pub const Decoder = struct {
    looks: std.ArrayList(*const NodeProps) = .empty,
    /// Where to copy looks, for a connection that frees each message's memory
    /// when done with it. Set `looks` to empty before freeing this at a tree.
    keep: ?Allocator = null,
    /// The most elements one message may hold. Each takes far more memory
    /// here than on the wire.
    max_elements: usize = std.math.maxInt(usize),
    /// An update could not be read, so looks may be missing until the next tree.
    needs_tree: bool = false,

    /// `a` also holds the looks, so its memory must last until the next tree,
    /// and for as long as the message is used. The message's text is in `data`.
    pub fn frame(self: *Decoder, a: Allocator, data: []const u8) DecodeError!Frame {
        const parsed = wire.decodeFrame(data) orelse return error.BadFrame;
        return .{ .header = parsed.header, .message = try self.decode(a, parsed.header.msg_type, parsed.payload) };
    }

    /// The same for a message without its header.
    pub fn decode(self: *Decoder, a: Allocator, kind: types.MessageType, payload: []const u8) DecodeError!WireMessage {
        return switch (kind) {
            .tree => {
                self.needs_tree = true;
                self.looks = .empty;
                var in = try self.columns(a, payload);
                if (in.changes.len != 0) return error.WrongForm;
                const root = try in.node(1);
                try in.finish();
                self.needs_tree = false;
                return .{ .tree = .{ .root = root } };
            },
            .patch => {
                if (self.needs_tree) return error.NeedsTree;
                errdefer self.needs_tree = true;
                var in = try self.columns(a, payload);
                var ops: std.ArrayList(types.PatchOp) = .empty;
                var it: Items = .{ .bytes = in.changes };
                while (try it.next()) |bytes| try ops.append(a, try in.change(bytes));
                try in.finish();
                return .{ .patch = .{ .ops = ops.items, .answers = in.answers } };
            },
            .define => {
                var slot: ?u32 = null;
                var value: ?CellValue = null;
                var r = try Reader.init(payload, budgets);
                while (try r.next()) |field| switch (field.id) {
                    1 => slot = try get(u32, .{ .id = 1, .prop = "" }, a, field),
                    2 => value = try get(CellValue, .{ .id = 2, .prop = "" }, a, field),
                    3 => return error.UnsupportedMessage,
                    else => {},
                };
                return .{ .define = .{ .slot = slot orelse return error.Missing, .value = .{ .cell = value orelse return error.Missing } } };
            },
            .env => .{ .env = .{ .env_info = try read(types.EnvInfo, a, payload) } },
            inline .data, .schema, .error_msg, .update, .subscribe => |tag| @unionInit(WireMessage, @tagName(tag), try read(@FieldType(WireMessage, @tagName(tag)), a, payload)),
            else => error.UnsupportedMessage,
        };
    }

    fn columns(self: *Decoder, a: Allocator, payload: []const u8) DecodeError!Columns {
        var out: Columns = .{ .a = a, .looks = &.{} };
        var r = try Reader.init(payload, budgets);
        while (try r.next()) |field| {
            if (field.id <= 7 and field.hint != .len_varint) return error.WrongForm;
            switch (field.id) {
                1 => {
                    var it: Items = .{ .bytes = field.payload };
                    while (try it.next()) |bytes| {
                        const look = try (self.keep orelse a).create(NodeProps);
                        look.* = .{};
                        try readNodeProps(a, &look_fields, 0, bytes, look);
                        if (self.keep) |k| look.* = try clone(k, look.*);
                        try self.looks.append(self.keep orelse a, look);
                    }
                },
                2 => out.ids.bytes = field.payload,
                3 => out.node_types = field.payload,
                4 => out.shown.bytes = field.payload,
                5 => out.children.bytes = field.payload,
                6 => out.own.bytes = field.payload,
                7 => out.changes = field.payload,
                8 => out.answers = try get(u32, .{ .id = 8, .prop = "" }, a, field),
                else => {},
            }
        }
        if (out.node_types.len > self.max_elements) return error.TooDeep;
        out.looks = self.looks.items;
        return out;
    }

    /// Elements being taken from their columns, each followed by its children.
    const Columns = struct {
        a: Allocator,
        looks: []const *const NodeProps,
        node_types: []const u8 = &.{},
        ids: Numbers = .{},
        shown: Numbers = .{},
        children: Numbers = .{},
        own: Items = .{ .bytes = &.{} },
        changes: []const u8 = &.{},
        answers: ?u32 = null,
        expected: u32 = 0,

        fn node(self: *Columns, depth: u32) DecodeError!types.VNode {
            if (depth > max_tree_depth) return error.TooDeep;
            if (self.node_types.len == 0) return error.NoSuchElement;
            const node_type = std.enums.fromInt(types.NodeType, self.node_types[0]) orelse return error.UnknownType;
            self.node_types = self.node_types[1..];
            const step = try self.ids.next();
            const id = self.expected +% ((step >> 1) ^ (0 -% (step & 1)));
            self.expected = id +% 1;
            const shown = try self.shown.next();
            if (shown > self.looks.len) return error.NoSuchLook;
            var out: types.VNode = .{ .id = id, .node_type = node_type, .props = if (shown == 0) .{} else self.looks[shown - 1].*, .children = &.{} };
            try readNodeProps(self.a, &own_fields, own_bit, try self.own.next() orelse return error.Missing, &out.props);
            const count = try self.children.next();
            // Before taking memory for them.
            if (count > self.node_types.len) return error.NoSuchElement;
            const kids = try self.a.alloc(types.VNode, count);
            for (kids) |*kid| kid.* = try self.node(depth + 1);
            out.children = kids;
            return out;
        }

        fn finish(self: *const Columns) DecodeError!void {
            // Lists of different lengths, or elements without a place.
            if (self.node_types.len + self.ids.bytes.len + self.shown.bytes.len + self.children.bytes.len + self.own.bytes.len != 0) return error.WrongForm;
        }

        fn change(self: *Columns, bytes: []const u8) DecodeError!types.PatchOp {
            const Raw = struct { target: u32, insert: ?u32 = null, remove_child: ?u32 = null, from: ?u32 = null, to: ?u32 = null, remove: bool = false, replace: bool = false, transition: ?u32 = null };
            const plain = [_]Entry{
                .{ .id = 1, .prop = "target" },
                .{ .id = 4, .prop = "insert" },
                .{ .id = 5, .prop = "remove_child" },
                .{ .id = 6, .prop = "from" },
                .{ .id = 7, .prop = "to" },
                .{ .id = 8, .prop = "remove" },
                .{ .id = 9, .prop = "replace" },
                .{ .id = 10, .prop = "transition" },
            };
            var raw: Raw = .{ .target = 0 };
            var set: ?NodeProps = null;
            var target = false;
            var r = try Reader.init(bytes, budgets);
            while (try r.next()) |field| {
                if (field.id == 1) target = true;
                if (field.id == 2 or field.id == 3) {
                    if (field.hint != .len_varint) return error.WrongForm;
                    if (set == null) set = .{};
                    if (field.id == 2) try readNodeProps(self.a, &look_fields, 0, field.payload, &set.?) else try readNodeProps(self.a, &own_fields, own_bit, field.payload, &set.?);
                }
                inline for (plain) |e| if (field.id == e.id) {
                    _ = try assign(e, self.a, &raw, field);
                };
            }
            if (!target or (raw.from == null) != (raw.to == null)) return error.Missing;
            var op: types.PatchOp = .{ .target = raw.target, .set = set, .remove = raw.remove, .transition_ref = raw.transition };
            if (raw.insert) |i| op.children_insert = .{ .index = i, .node = try self.node(1) };
            if (raw.remove_child) |i| op.children_remove = .{ .index = i };
            if (raw.from) |from| op.children_move = .{ .from = from, .to = raw.to.? };
            if (raw.replace) op.replace = try self.node(1);
            return op;
        }
    };
};

test {
    _ = @import("encoding_test.zig");
}

pub const testing_tables = .{ .look = look_fields, .own = own_fields, .fieldsOf = fieldsOf, .Bits = Bits, .Fixed = Fixed };
