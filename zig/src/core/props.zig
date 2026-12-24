//! One table of the properties on the wire, and code derived from the types:
//! encoding, decoding and copying. To add a property, add a field to
//! `types.NodeProps`, give it a key here and in ../../../src/core/prop-keys.ts,
//! and a place in the viewer (`Look`, `Own` or `Extra`).
//!
//! On the wire enums are their names with "-" for "_", structs are maps with
//! camelCase keys, and unset properties are absent.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const cbor = @import("cbor.zig");
const Value = cbor.Value;
const Entry = cbor.Entry;
const NodeProps = types.NodeProps;

/// Never reuse a number. Retired: 21 margin, 28 opacity, 46 fontFamily,
/// 60 virtualHeight, 61 virtualWidth, 73 disabled, 80 data, 81 format,
/// 82 altText, 83 mode, 93 transition. 96 is reserved for popup anchors.
pub const keys = .{
    .text_alt = 3,
    .direction = 10,
    .wrap = 11,
    .justify = 12,
    .@"align" = 13,
    .gap = 14,
    .padding = 20,
    .border = 25,
    .border_radius = 26,
    .background = 27,
    .shadow = 29,
    .width = 35,
    .height = 36,
    .flex = 37,
    .min_width = 38,
    .min_height = 39,
    .max_width = 40,
    .max_height = 41,
    .rules = 42,
    .content = 45,
    .size = 47,
    .weight = 48,
    .color = 49,
    .decoration = 50,
    .text_align = 51,
    .italic = 52,
    .runs = 53,
    .face = 54,
    .text_overflow = 55,
    .min_text_size = 56,
    .line_height = 57,
    .scroll_top = 62,
    .scroll_left = 63,
    .schema = 64,
    .content_size = 65,
    .value = 70,
    .placeholder = 71,
    .multiline = 72,
    .input_mode = 74,
    .max_length = 75,
    .secret = 76,
    .preserve_focus = 77,
    .picture = 84,
    .fit = 85,
    .interactive = 90,
    .tab_index = 91,
    .style = 92,
    .states = 94,
    .cursor = 95,
    .role = 100,
    .name = 101,
    .description = 102,
    .action = 103,
    .toggle = 104,
    .collection = 105,
    .range = 106,
};

comptime {
    @setEvalBranchQuota(20_000);
    const names = std.meta.fieldNames(@TypeOf(keys));
    for (names, 0..) |name, i| {
        if (!@hasField(NodeProps, name)) @compileError("no such property: " ++ name);
        for (names[0..i]) |other| if (@field(keys, other) == @field(keys, name)) @compileError("two properties have the key of " ++ name);
    }
    for (std.meta.fieldNames(NodeProps)) |name| {
        if (!std.mem.eql(u8, name, "unknown_props") and !@hasField(@TypeOf(keys), name)) @compileError("give this property a key: " ++ name);
    }
}

pub const WireError = cbor.CborError || error{InvalidVector};
const ReadError = WireError || error{UnknownName};

/// Append every property that is set.
pub fn encode(a: Allocator, p: *const NodeProps, out: *std.ArrayList(Entry)) cbor.CborError!void {
    inline for (comptime std.meta.fieldNames(@TypeOf(keys))) |name| {
        if (@field(p, name)) |v| try out.append(a, .{ .key = .{ .int = @field(keys, name) }, .value = try toValue(a, v) });
    }
    for (p.unknown_props orelse &.{}) |u| {
        try out.append(a, .{ .key = .{ .int = u.key }, .value = try cbor.decodeValue(a, u.raw) });
    }
}

/// `skip` holds the integer keys that the caller handles itself. A property
/// this build does not know, or a name it does not know for one, is kept for
/// passing on and otherwise ignored.
pub fn decode(a: Allocator, entries: []const Entry, skip: []const i64) WireError!NodeProps {
    var p: NodeProps = .{};
    var unknown: std.ArrayList(types.UnknownProp) = .empty;
    next: for (entries) |e| {
        const key = switch (e.key) {
            .int => |k| k,
            .str => continue,
        };
        if (std.mem.indexOfScalar(i64, skip, key) != null) continue;
        inline for (comptime std.meta.fieldNames(@TypeOf(keys))) |name| {
            if (key == @field(keys, name)) {
                const T = @typeInfo(@FieldType(NodeProps, name)).optional.child;
                @field(p, name) = fromValue(a, T, e.value) catch |err| switch (err) {
                    error.UnknownName => break,
                    else => |other| return other,
                };
                continue :next;
            }
        }
        try unknown.append(a, .{ .key = std.math.cast(u32, key) orelse return error.InvalidVector, .raw = try cbor.encodeValue(a, e.value) });
    }
    if (unknown.items.len > 0) p.unknown_props = unknown.items;
    return p;
}

pub fn toValue(a: Allocator, v: anytype) Allocator.Error!Value {
    const T = @TypeOf(v);
    switch (T) {
        []const u8 => return .{ .string = v },
        types.FontWeight => return Value.int(@intFromEnum(v)),
        types.Spacing => return switch (v) {
            .uniform => |n| Value.num(n),
            inline else => |list| toValue(a, list),
        },
        types.Dimension => return switch (v) {
            .number => |n| Value.num(n),
            .string => |s| .{ .string = s },
        },
        types.ColorRef => return switch (v) {
            .literal => |s| .{ .string = s },
            .slot => |n| Value.int(n),
        },
        types.Picture => return switch (v) {
            .icon => |i| toValue(a, i),
            .slot => |n| Value.int(n),
        },
        types.SizeRule.Source => {
            const entries = try a.alloc(Entry, 1);
            entries[0] = switch (v) {
                .units => |n| .{ .key = .{ .str = "units" }, .value = Value.num(n) },
                inline else => |id, tag| .{ .key = .{ .str = camel(@tagName(tag)) }, .value = Value.int(id) },
            };
            return .{ .map = entries };
        },
        else => {},
    }
    switch (@typeInfo(T)) {
        .bool => return .{ .boolean = v },
        .int => return Value.int(v),
        .float => return Value.num(v),
        .@"enum" => return .{ .string = switch (v) {
            inline else => |tag| wireName(@tagName(tag)),
        } },
        .pointer, .array => {
            const items = try a.alloc(Value, v.len);
            for (v, items) |x, *item| item.* = try toValue(a, x);
            return .{ .array = items };
        },
        .@"struct" => |s| {
            var entries: std.ArrayList(Entry) = .empty;
            inline for (s.fields) |f| {
                const x = @field(v, f.name);
                const key: cbor.MapKey = .{ .str = camel(f.name) };
                if (@typeInfo(f.type) == .optional) {
                    if (x) |set| try entries.append(a, .{ .key = key, .value = try toValue(a, set) });
                } else if (T != types.CollectionInfo or !std.meta.eql(x, comptime f.defaultValue().?)) {
                    // Most collection fields are zero, meaning unspecified.
                    try entries.append(a, .{ .key = key, .value = try toValue(a, x) });
                }
            }
            return .{ .map = entries.items };
        },
        else => @compileError("no wire form for " ++ @typeName(T)),
    }
}

pub fn fromValue(a: Allocator, comptime T: type, v: Value) ReadError!T {
    switch (T) {
        []const u8 => return v.asString(),
        types.FontWeight => return @enumFromInt(try integer(u16, v)),
        types.Spacing => {
            if (v != .array) return .{ .uniform = @floatCast(try v.asF64()) };
            return switch (v.array.len) {
                2 => .{ .axis = try fromValue(a, [2]f32, v) },
                4 => .{ .sides = try fromValue(a, [4]f32, v) },
                else => error.InvalidVector,
            };
        },
        types.Dimension => return if (v == .string) .{ .string = v.string } else .{ .number = @floatCast(try v.asF64()) },
        types.ColorRef => return if (v == .string) .{ .literal = v.string } else .{ .slot = try integer(u32, v) },
        types.Picture => return if (v == .string) .{ .icon = try fromValue(a, types.Icon, v) } else .{ .slot = try integer(u32, v) },
        types.SizeRule.Source => {
            if (v.mapGetStr("units")) |n| return .{ .units = @floatCast(try n.asF64()) };
            inline for (.{ "natural_of", "width_of", "height_of" }) |tag| {
                if (v.mapGetStr(camel(tag))) |id| return @unionInit(T, tag, try integer(u32, id));
            }
            return error.UnknownName;
        },
        else => {},
    }
    switch (@typeInfo(T)) {
        .bool => return v.asBool(),
        .int => return integer(T, v),
        .float => return @floatCast(try v.asF64()),
        .@"enum" => |e| {
            const name = try v.asString();
            inline for (e.fields) |f| if (std.mem.eql(u8, name, wireName(f.name))) return @enumFromInt(f.value);
            return error.UnknownName;
        },
        .pointer => |p| {
            if (v != .array) return error.UnexpectedType;
            const items = try a.alloc(p.child, v.array.len);
            for (items, v.array) |*item, x| item.* = try fromValue(a, p.child, x);
            return items;
        },
        .array => |info| {
            if (v != .array or v.array.len != info.len) return error.InvalidVector;
            var out: T = undefined;
            for (&out, v.array) |*item, x| item.* = try fromValue(a, info.child, x);
            return out;
        },
        .@"struct" => |s| {
            if (v != .map) return error.UnexpectedType;
            var out: T = undefined;
            inline for (s.fields) |f| {
                const F = if (@typeInfo(f.type) == .optional) @typeInfo(f.type).optional.child else f.type;
                @field(out, f.name) = if (v.mapGetStr(camel(f.name))) |x|
                    try fromValue(a, F, x)
                else
                    f.defaultValue() orelse return error.InvalidVector;
            }
            return out;
        },
        else => @compileError("no wire form for " ++ @typeName(T)),
    }
}

/// Numbers from the wire may not fit.
pub fn integer(comptime T: type, v: Value) cbor.CborError!T {
    return std.math.cast(T, try v.asI64()) orelse error.UnexpectedType;
}

/// Copy everything `v` points to.
pub fn clone(a: Allocator, v: anytype) Allocator.Error!@TypeOf(v) {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum", .void => return v,
        .optional => return if (v) |x| try clone(a, x) else null,
        .pointer => |p| {
            const out = try a.alloc(p.child, v.len);
            for (out, v) |*to, x| to.* = try clone(a, x);
            return out;
        },
        .array => {
            var out: T = undefined;
            for (&out, v) |*to, x| to.* = try clone(a, x);
            return out;
        },
        .@"struct" => |s| {
            var out: T = undefined;
            inline for (s.fields) |f| @field(out, f.name) = try clone(a, @field(v, f.name));
            return out;
        },
        .@"union" => switch (v) {
            inline else => |x, tag| return @unionInit(T, @tagName(tag), try clone(a, x)),
        },
        else => @compileError("cannot copy " ++ @typeName(T)),
    }
}

/// `min_width` is "minWidth" as a key.
pub fn camel(comptime name: []const u8) []const u8 {
    return comptime name: {
        var out: []const u8 = "";
        var up = false;
        for (name) |c| {
            if (c != '_') out = out ++ [_]u8{if (up) std.ascii.toUpper(c) else c};
            up = c == '_';
        }
        break :name out;
    };
}

/// `at_least` is "at-least" as a value.
fn wireName(comptime name: []const u8) []const u8 {
    return comptime name: {
        var out: [name.len]u8 = name[0..name.len].*;
        for (&out) |*c| if (c.* == '_') {
            c.* = '-';
        };
        const done = out;
        break :name &done;
    };
}

const t = std.testing;

/// Some value of `T`, different for each `seed`.
fn example(comptime T: type, seed: u32) T {
    return switch (T) {
        []const u8 => ([_][]const u8{ "one", "", "日本" })[seed % 3],
        types.FontWeight => @enumFromInt(@as(u16, @intCast(100 + seed % 9 * 100))),
        else => switch (@typeInfo(T)) {
            .bool => seed % 2 == 0,
            .int => @intCast(seed % 100),
            .float => @as(T, @floatFromInt(seed % 50)) + 0.5,
            .@"enum" => |e| @enumFromInt(seed % @as(u32, e.fields.len)),
            .optional => |o| if (seed % 3 == 0) null else example(o.child, seed),
            .pointer => |p| &struct {
                const list = [_]p.child{ example(p.child, 1), example(p.child, 5) };
            }.list,
            .array => |info| out: {
                var out: T = undefined;
                for (&out, 0..) |*x, i| x.* = example(info.child, seed + @as(u32, @truncate(i)));
                break :out out;
            },
            .@"struct" => |s| out: {
                var out: T = undefined;
                inline for (s.fields, 0..) |f, i| @field(out, f.name) = example(f.type, seed + @as(u32, @intCast(i)));
                break :out out;
            },
            .@"union" => |u| out: {
                inline for (u.fields, 0..) |f, i| if (seed % @as(u32, u.fields.len) == i) break :out @unionInit(T, f.name, example(f.type, seed));
                unreachable;
            },
            else => comptime unreachable,
        },
    };
}

test "every property survives the wire, whatever its value" {
    @setEvalBranchQuota(100_000);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..60) |n| {
        const seed: u32 = @intCast(n);
        var p: NodeProps = .{};
        inline for (comptime std.meta.fieldNames(@TypeOf(keys)), 0..) |name, i| {
            const T = @typeInfo(@FieldType(NodeProps, name)).optional.child;
            const at = seed + @as(u32, @intCast(i));
            if (at % 4 != 0) @field(p, name) = example(T, at);
        }
        const copy = try clone(a, p);
        try t.expectEqualDeep(p, copy);
        var out: std.ArrayList(Entry) = .empty;
        try encode(a, &copy, &out);
        const bytes = try cbor.encodeValue(a, .{ .map = out.items });
        const back = try decode(a, (try cbor.decodeValue(a, bytes)).map, &.{});
        try t.expectEqualDeep(p, back);
    }
}

test "what a newer version sends is passed on" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = [_]Entry{
        .{ .key = .{ .int = keys.gap }, .value = Value.num(4) },
        .{ .key = .{ .int = keys.cursor }, .value = .{ .string = "zoom-in" } },
        .{ .key = .{ .int = 400 }, .value = .{ .boolean = true } },
    };
    const p = try decode(a, &entries, &.{});
    try t.expectEqual(@as(?f32, 4), p.gap);
    try t.expect(p.cursor == null);
    var out: std.ArrayList(Entry) = .empty;
    try encode(a, &p, &out);
    try t.expectEqualSlices(u8, try cbor.encodeValue(a, .{ .map = @constCast(&entries) }), try cbor.encodeValue(a, .{ .map = out.items }));
    // A number that cannot be right is an error, not a crash.
    const bad = [_]Entry{.{ .key = .{ .int = keys.style }, .value = Value.num(1e12) }};
    try t.expectError(error.UnexpectedType, decode(a, &bad, &.{}));
}
