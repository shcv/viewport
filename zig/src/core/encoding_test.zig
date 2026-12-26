const std = @import("std");
const t = std.testing;
const types = @import("types.zig");
const encoding = @import("encoding.zig");
const props = @import("props.zig");
const camel = props.camel;
const CellValue = @import("expr.zig").CellValue;
const CompoundEntry = @import("expr.zig").CompoundEntry;
const tables = encoding.testing_tables;
const golden = @import("golden_paths");
const Encoder = encoding.Encoder;
const Decoder = encoding.Decoder;
const Message = encoding.WireMessage;
const NodeProps = types.NodeProps;
const VNode = types.VNode;
const Writer = @import("../vendor/isoform/writer.zig").TaggedWriter;
const Allocator = std.mem.Allocator;

fn json(a: Allocator, comptime path: []const u8) !std.json.Value {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, golden.dir ++ path, a, .limited(4 << 20));
    return std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
}

// ── The schema ─────────────────────────────────────────────────────

fn find(list: std.json.Value, key: []const u8, name: []const u8) ?std.json.ObjectMap {
    for (list.array.items) |x| if (std.mem.eql(u8, x.object.get(key).?.string, name)) return x.object;
    return null;
}

/// What the schema calls the field of a property.
fn fieldName(comptime e: anytype) []const u8 {
    if (e.name) |name| return name;
    const plain = comptime camel(e.prop);
    const kind = e.tag orelse return plain;
    if (std.mem.eql(u8, e.prop, "source")) return comptime camel(kind);
    if (std.mem.eql(u8, kind, "slot")) return plain ++ "Slot";
    if (std.mem.eql(u8, kind, "string")) return plain ++ "Text";
    return plain;
}

fn checkMessage(schema: std.json.ObjectMap, name: []const u8, comptime P: type, comptime entries: anytype) anyerror!void {
    @setEvalBranchQuota(100_000);
    errdefer std.debug.print("in message {s}\n", .{name});
    const fields = find(schema.get("messages").?, "name", name).?.get("fields").?;
    try t.expectEqual(entries.len, fields.array.items.len);
    inline for (entries, 1..) |e, i| {
        // Decoding finds a field by its place in the table.
        try t.expectEqual(i, e.id);
        const want = fields.array.items[i - 1].object;
        errdefer std.debug.print("at field {s}\n", .{e.prop});
        try t.expectEqual(@as(i64, i), want.get("id").?.integer);
        try t.expectEqualStrings(want.get("name").?.string, fieldName(e));
        try t.expectEqual(e.req, !want.get("optional").?.bool);
        const F = @FieldType(P, e.prop);
        const V = if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F;
        try checkKind(schema, name, want, if (e.tag) |tag| @FieldType(V, tag) else V, e.prefix);
    }
}

fn checkKind(schema: std.json.ObjectMap, message: []const u8, field: std.json.ObjectMap, comptime T: type, comptime prefix: anytype) anyerror!void {
    const kind = field.get("kind").?.object;
    const form = kind.get("type").?.string;
    if (comptime tables.Bits(T)) |B| {
        try t.expectEqualStrings("fixed", form);
        try t.expectEqual(@as(i64, @sizeOf(B)), kind.get("width").?.integer);
        if (@typeInfo(T) != .@"enum" or T == types.FontWeight) return;
        for (schema.get("profile").?.object.get("fields").?.array.items) |rule| {
            if (!std.mem.eql(u8, rule.object.get("message").?.string, message) or rule.object.get("field_id").?.integer != field.get("id").?.integer) continue;
            const names = schema.get("profile").?.object.get("enums").?.object.get(rule.object.get("enum").?.string).?.object.get("variants").?.object;
            try t.expectEqual(std.meta.fields(T).len, names.count());
            inline for (std.meta.fields(T)) |f| {
                var buf: [f.name.len]u8 = undefined;
                _ = std.mem.replace(u8, f.name, "_", "-", &buf);
                try t.expectEqual(@as(i64, f.value), names.get(&buf).?.integer);
            }
            return;
        }
        return error.NoNamesInSchema;
    }
    if (T == []const u8) return t.expectEqualStrings("bytes", form);
    if (T == types.Spacing) {
        try t.expectEqualStrings("list", form);
        return t.expectEqual(4, kind.get("element").?.object.get("width").?.integer);
    }
    if (@typeInfo(T) == .pointer) {
        const Item = std.meta.Child(T);
        const item = kind.get("element").?.object;
        const packing = if (field.get("element_packing")) |p| p.string else "";
        if (Item == u32) {
            try t.expectEqual(4, item.get("width").?.integer);
            return t.expectEqualStrings("varint", packing);
        }
        if (comptime tables.Fixed(Item)) return t.expectEqual(@sizeOf(Item), item.get("width").?.integer);
        try t.expectEqual(@as(i64, if (prefix == .fixed1) 1 else 4), item.get("size_prefix").?.integer);
        try t.expectEqualStrings(if (prefix == .fixed1) "" else "varint", packing);
        if (Item == []const u8) return;
        return checkContent(schema, item.get("message").?.string, Item);
    }
    try checkContent(schema, kind.get("message").?.string, T);
}

fn checkContent(schema: std.json.ObjectMap, name: []const u8, comptime T: type) anyerror!void {
    if (T == CellValue or T == types.DataValue) return t.expectEqualStrings("Value", name);
    try checkMessage(schema, name, T, comptime tables.fieldsOf(T));
}

test "the tables say what the schema says" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const schema = (try json(arena.allocator(), "/../../specs/schema/viewport.json")).object;
    try checkMessage(schema, "Look", NodeProps, tables.look);
    try checkMessage(schema, "Own", NodeProps, tables.own);
    inline for (.{
        .{ "Data", types.DataMessage },   .{ "Schema", types.SchemaMessage }, .{ "Env", types.EnvInfo },
        .{ "Error", types.ErrorMessage }, .{ "Update", types.UpdateMessage }, .{ "Subscribe", types.SubscribeMessage },
    }) |m| try checkContent(schema, m[0], m[1]);
    // The fields of the top message are the message types.
    for (find(schema.get("messages").?, "name", "Message").?.get("fields").?.array.items) |f| {
        const name = f.object.get("name").?.string;
        const kind = std.enums.fromInt(types.MessageType, f.object.get("id").?.integer).?;
        try t.expectEqualStrings(if (kind == .error_msg) "error" else @tagName(kind), name);
    }
    // Every property has a field.
    @setEvalBranchQuota(200_000);
    inline for (comptime std.meta.fieldNames(NodeProps)) |name| {
        if (comptime std.mem.eql(u8, name, "unknown_props")) continue;
        comptime var found = false;
        inline for (tables.look ++ tables.own) |e| {
            if (comptime std.mem.eql(u8, e.prop, name)) found = true;
        }
        if (!found) {
            std.debug.print("no field for {s}\n", .{name});
            return error.NoField;
        }
    }
}

// ── The shared payloads ────────────────────────────────────────────

/// A value of ours from the JSON of the TypeScript types.
fn from(comptime T: type, a: Allocator, v: std.json.Value) anyerror!T {
    @setEvalBranchQuota(100_000);
    switch (T) {
        []const u8 => return v.string,
        types.FontWeight => return @enumFromInt(v.integer),
        types.Dimension => return if (v == .string) .{ .string = v.string } else .{ .number = try from(f32, a, v) },
        types.ColorRef => return if (v == .string) .{ .literal = v.string } else .{ .slot = @intCast(v.integer) },
        types.Picture => return if (v == .string) .{ .icon = try from(types.Icon, a, v) } else .{ .slot = @intCast(v.integer) },
        types.Spacing => {
            if (v != .array) return .{ .uniform = try from(f32, a, v) };
            const n = try from([]const f32, a, v);
            return if (n.len == 2) .{ .axis = n[0..2].* } else .{ .sides = n[0..4].* };
        },
        types.SizeRule.Source => {
            inline for (std.meta.fields(T)) |f| if (v.object.get(camel(f.name))) |x| return @unionInit(T, f.name, try from(f.type, a, x));
            return error.UnknownProperty;
        },
        types.DataValue => return switch (v) {
            .null => .null_val,
            .bool => |b| .{ .boolean = b },
            .integer => |n| if (n < 0) .{ .int = n } else .{ .uint = @intCast(n) },
            .float => |n| .{ .float = n },
            .string => |s| .{ .string = s },
            else => error.UnknownProperty,
        },
        CellValue => switch (v) {
            .integer, .float => return .{ .number = try from(f64, a, v) },
            .bool => |b| return .{ .boolean = b },
            .string => |s| return .{ .string = s },
            .array => |list| return .{ .expr = .{ .op = list.items[0].string, .args = @constCast((try from([]const CellValue, a, v)))[1..] } },
            .object => |o| {
                const states = o.get("states").?.object;
                const entries = try a.alloc(CompoundEntry, states.count());
                for (entries, states.keys(), states.values()) |*e, key, x| e.* = .{ .state = key, .value = try from(CellValue, a, x) };
                return .{ .compound = .{ .entries = entries } };
            },
            else => return error.UnknownProperty,
        },
        types.Flags => {
            var out: types.Flags = .{};
            for (v.array.items) |item| if (item == .integer) {
                out = @bitCast(@as(u16, @bitCast(out)) | @as(u16, 1) << @intCast(item.integer));
            } else inline for (std.meta.fields(types.Flags)) |f| {
                if (f.type != bool) continue;
                var buf = f.name[0..].*;
                std.mem.replaceScalar(u8, &buf, '_', '-');
                if (std.mem.eql(u8, &buf, item.string)) @field(out, f.name) = true;
            };
            return out;
        },
        types.Corners => {
            var out: types.Corners = .{};
            inline for (std.meta.fields(types.Corners), 0..) |f, i| @field(out, f.name) = std.meta.stringToEnum(types.Corner, v.array.items[i].string).?;
            return out;
        },
        types.SlotValue => return .{ .cell = try from(CellValue, a, v.object.get("value").?) },
        else => {},
    }
    switch (@typeInfo(T)) {
        .bool => return v.bool,
        .int => return @intCast(v.integer),
        .float => return if (v == .integer) @floatFromInt(v.integer) else @floatCast(v.float),
        .optional => |o| return try from(o.child, a, v),
        .@"enum" => {
            const name = try a.dupe(u8, v.string);
            std.mem.replaceScalar(u8, name, '-', '_');
            return std.meta.stringToEnum(T, name) orelse error.UnknownProperty;
        },
        .pointer => |p| {
            const out = try a.alloc(p.child, v.array.items.len);
            for (out, v.array.items) |*to, x| to.* = try from(p.child, a, x);
            return out;
        },
        .@"struct" => |s| {
            var out: T = undefined;
            var used: usize = 0;
            inline for (s.fields) |f| {
                const name = comptime for (.{ .{ "col_type", "type" }, .{ "node_type", "type" }, .{ "schema_ref", "schema" }, .{ "transition_ref", "transition" } }) |r| {
                    if (std.mem.eql(u8, f.name, r[0])) break r[1];
                } else camel(f.name);
                if (v.object.get(name)) |x| {
                    @field(out, f.name) = try from(f.type, a, x);
                    used += 1;
                } else if (f.defaultValue()) |d| {
                    @field(out, f.name) = d;
                } else if (@typeInfo(f.type) == .pointer) {
                    @field(out, f.name) = &.{};
                } else return error.MissingProperty;
            }
            if (T == VNode) if (v.object.get("textAlt")) |x| {
                out.props.text_alt = x.string;
                used += 1;
            };
            // Each message also has its type.
            if (used != v.object.count() and (NodeProps == T or used + 1 != v.object.count())) return error.UnknownProperty;
            return out;
        },
        else => comptime unreachable,
    }
}

fn toMessage(a: Allocator, v: std.json.Value) !Message {
    const o = v.object;
    switch (std.enums.fromInt(types.MessageType, o.get("type").?.integer).?) {
        .env => return .{ .env = .{ .env_info = try from(types.EnvInfo, a, o.get("env").?) } },
        .data => {
            const row = o.get("row").?;
            if (row == .array) return .{ .data = try from(types.DataMessage, a, v) };
            const values = try a.alloc(types.DataValue, row.object.count());
            for (values, row.object.values()) |*to, x| to.* = try from(types.DataValue, a, x);
            return .{ .data = .{ .row = values, .row_keys = row.object.keys() } };
        },
        .update => {
            const list = o.get("updates").?.array.items;
            const out = try a.alloc(types.CellUpdateWire, list.len);
            for (out, list) |*to, x| {
                const attach = if (x.object.get("attach")) |at| at.object else std.json.ObjectMap.empty;
                const entries = try a.alloc(types.AttachEntryWire, attach.count());
                for (entries, attach.keys(), attach.values()) |*e, key, y| e.* = .{ .slot = try std.fmt.parseInt(u32, key, 10), .value = try from(CellValue, a, y) };
                to.* = .{ .slot = @intCast(x.object.get("slot").?.integer), .value = try from(CellValue, a, x.object.get("value").?), .seq = @intCast(x.object.get("seq").?.integer), .attach = entries };
            }
            return .{ .update = .{ .updates = out } };
        },
        inline .define, .tree, .patch, .schema, .error_msg, .subscribe => |tag| return @unionInit(Message, @tagName(tag), try from(@FieldType(Message, @tagName(tag)), a, v)),
        else => return error.UnknownProperty,
    }
}

const Payload = struct { name: []const u8, message: Message, bytes: []const u8 };

fn payloads(a: Allocator) ![]const Payload {
    const list = (try json(a, "/payloads.json")).object.get("vectors").?.array.items;
    const out = try a.alloc(Payload, list.len);
    for (out, list) |*to, v| {
        const name = v.object.get("name").?.string;
        errdefer std.debug.print("in {s}\n", .{name});
        const hex = v.object.get("payload").?.string;
        to.* = .{ .name = name, .message = try toMessage(a, v.object.get("message").?), .bytes = try std.fmt.hexToBytes(try a.alloc(u8, hex.len / 2), hex) };
    }
    return out;
}

test "the same bytes as TypeScript, and the same message back" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (try payloads(a)) |p| {
        errdefer std.debug.print("in {s}\n", .{p.name});
        var encoder: Encoder = .init(t.allocator);
        defer encoder.deinit();
        // Say that the other side has the page. Its looks are none.
        encoder.needs_tree = false;
        try t.expectEqualSlices(u8, p.bytes, try encoder.encode(a, p.message));
        var decoder: Decoder = .{};
        try t.expectEqualDeep(p.message, try decoder.decode(a, p.message.messageType(), p.bytes));
    }
}

// ── Properties ─────────────────────────────────────────────────────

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
    for (0..60) |seed| {
        var p: NodeProps = .{};
        inline for (comptime std.meta.fieldNames(NodeProps), 0..) |name, i| {
            if (comptime std.mem.eql(u8, name, "unknown_props")) continue;
            const T = @typeInfo(@FieldType(NodeProps, name)).optional.child;
            const at: u32 = @intCast(seed + i);
            if (at % 4 != 0) @field(p, name) = example(T, at);
        }
        const copy = try props.clone(a, p);
        try t.expectEqualDeep(p, copy);
        var ops = [_]types.PatchOp{.{ .target = 7, .set = p }};
        for ([_]Message{ .{ .tree = .{ .root = .{ .id = 1, .node_type = .box, .props = p, .children = &.{} } } }, .{ .patch = .{ .ops = &ops } } }) |m| {
            var encoder: Encoder = .init(t.allocator);
            defer encoder.deinit();
            encoder.needs_tree = false;
            var decoder: Decoder = .{};
            try t.expectEqualDeep(m, try decoder.decode(a, m.messageType(), try encoder.encode(a, m)));
        }
    }
}

test "what a newer version sends is passed on" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Field 200 of a look, and a cursor and a role with no name here yet.
    var w: Writer = .init(a);
    try w.beginList(1, .varint);
    try w.beginItem(.varint);
    try w.fieldFixed(4, &.{ 0, 0, 128, 64 });
    try w.fieldFixed(33, &.{99});
    try w.fieldBlob(200, .varint, "new");
    try w.endItem();
    try w.endList();
    for ([_]u8{ 10, 0, 1, 0 }, 2..) |b, id| try w.fieldBlob(@intCast(id), .varint, &.{b});
    try w.beginList(6, .varint);
    try w.beginItem(.varint);
    try w.fieldFixed(5, &.{250});
    try w.fieldFixed(300, &.{ 7, 0 });
    try w.endItem();
    try w.endList();
    var decoder: Decoder = .{};
    var m = try decoder.decode(a, .tree, w.list.items);
    try t.expectEqual(4, m.tree.root.props.gap);
    try t.expect(m.tree.root.props.cursor == null and m.tree.root.props.role == null);
    try t.expectEqual(4, m.tree.root.props.unknown_props.?.len);
    var encoder: Encoder = .init(t.allocator);
    defer encoder.deinit();
    try t.expectEqualSlices(u8, w.list.items, try encoder.encode(a, m));
    // Setting the property here replaces the value that was not understood.
    m.tree.root.props.cursor = .text;
    const again = try decoder.decode(a, .tree, try encoder.encode(a, m));
    try t.expectEqual(.text, again.tree.root.props.cursor);
    try t.expectEqual(3, again.tree.root.props.unknown_props.?.len);
}

test "a value that must be known is an error if it is not" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A column of type 99.
    var w: Writer = .init(a);
    try w.fieldFixed(1, &.{ 5, 0, 0, 0 });
    try w.beginList(2, .varint);
    try w.beginItem(.varint);
    try w.fieldFixed(1, &.{ 0, 0, 0, 0 });
    try w.fieldBlob(2, .varint, "x");
    try w.fieldFixed(3, &.{99});
    try w.endItem();
    try w.endList();
    var decoder: Decoder = .{};
    try t.expectError(error.Missing, decoder.decode(a, .schema, w.list.items));
}

test "looks are sent once, and after a failure only with a new tree" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tree: Message = .{ .tree = .{ .root = .{ .id = 1, .node_type = .box, .props = .{ .gap = 3 }, .children = &.{} } } };
    var ops = [_]types.PatchOp{.{ .target = 1, .children_insert = .{ .index = 0, .node = .{ .id = 2, .node_type = .text, .props = .{ .gap = 3, .content = "x" }, .children = &.{} } } }};
    const patch: Message = .{ .patch = .{ .ops = &ops } };
    var encoder: Encoder = .init(t.allocator);
    defer encoder.deinit();
    var decoder: Decoder = .{};
    const first = try encoder.encode(a, tree);
    _ = try decoder.decode(a, .tree, first);
    const bytes = try encoder.encode(a, patch);
    try t.expectEqualDeep(patch, try decoder.decode(a, .patch, bytes));
    var fresh: Decoder = .{};
    try t.expectError(error.NoSuchLook, fresh.decode(a, .patch, bytes));
    try t.expectError(error.NeedsTree, fresh.decode(a, .patch, bytes));
    _ = try fresh.decode(a, .tree, first);
    // A page too deep to send.
    var deep: VNode = .{ .id = 0, .node_type = .box, .props = .{}, .children = &.{} };
    for (0..encoding.max_tree_depth) |i| {
        const child = try a.alloc(VNode, 1);
        child[0] = deep;
        deep = .{ .id = @intCast(i + 1), .node_type = .box, .props = .{}, .children = child };
    }
    try t.expectError(error.TooDeep, encoder.encode(a, .{ .tree = .{ .root = deep } }));
    try t.expectError(error.NeedsTree, encoder.encode(a, patch));
    try t.expectEqualSlices(u8, first, try encoder.encode(a, tree));
    try t.expectEqualDeep(patch, try decoder.decode(a, .patch, try encoder.encode(a, patch)));
}

test "damaged messages are errors" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const list = try payloads(arena.allocator());
    var work = std.heap.ArenaAllocator.init(t.allocator);
    defer work.deinit();
    var rng = std.Random.DefaultPrng.init(7);
    const r = rng.random();
    var refused: usize = 0;
    for (0..50_000) |_| {
        _ = work.reset(.retain_capacity);
        const p = list[r.uintLessThan(usize, list.len)];
        const bytes = try work.allocator().dupe(u8, p.bytes);
        for (0..1 + r.uintLessThan(usize, 3)) |_| bytes[r.uintLessThan(usize, bytes.len)] = r.int(u8);
        const cut = if (r.boolean()) bytes else bytes[0..r.uintLessThan(usize, bytes.len)];
        var decoder: Decoder = .{};
        const m = decoder.decode(work.allocator(), p.message.messageType(), cut) catch {
            refused += 1;
            continue;
        };
        // What was accepted can be sent.
        var encoder: Encoder = .init(work.allocator());
        encoder.needs_tree = false;
        _ = try encoder.encode(work.allocator(), m);
    }
    try t.expect(refused > 20_000);
}

test "a viewer's cell values travel as maps, as the protocol's UPDATE has them" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fields = [_]@import("expr.zig").RawField{
        .{ .key = "target", .value = .null_val },
        .{ .key = "x", .value = .{ .number = 2.5 } },
        .{ .key = "key", .value = .{ .string = "Enter" } },
        .{ .key = "states", .value = .{ .boolean = true } },
        .{ .key = "seq", .value = .{ .number = 7 } },
    };
    const msg: Message = .{ .update = .{ .updates = &.{.{ .slot = 130, .value = .{ .raw = .{ .fields = &fields } }, .seq = 7 }} } };
    var encoder: Encoder = .init(t.allocator);
    defer encoder.deinit();
    var decoder: Decoder = .{};
    const back = try decoder.decode(a, .update, try encoder.encode(a, msg));
    try t.expectEqualDeep(msg, back);
}

test "a decoder can keep its looks apart from the messages" {
    var looks = std.heap.ArenaAllocator.init(t.allocator);
    defer looks.deinit();
    var message = std.heap.ArenaAllocator.init(t.allocator);
    var encoder: Encoder = .init(t.allocator);
    defer encoder.deinit();
    var decoder: Decoder = .{ .keep = looks.allocator() };
    var kids = [_]VNode{.{ .id = 2, .node_type = .text, .props = .{ .face = "mono", .content = "a" }, .children = &.{} }};
    const root: VNode = .{ .id = 1, .node_type = .box, .props = .{}, .children = &kids };
    const tree = try message.allocator().dupe(u8, try encoder.encode(message.allocator(), .{ .tree = .{ .root = root } }));
    _ = try decoder.decode(message.allocator(), .tree, tree);
    message.deinit();
    try t.expectEqualStrings("mono", decoder.looks.items[0].face.?);
    decoder.max_elements = 1;
    var next = std.heap.ArenaAllocator.init(t.allocator);
    defer next.deinit();
    try t.expectError(error.TooDeep, decoder.decode(next.allocator(), .tree, try encoder.encode(next.allocator(), .{ .tree = .{ .root = root } })));
}
