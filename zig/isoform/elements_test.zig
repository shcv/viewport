const std = @import("std");
const t = std.testing;
const vp = @import("viewport");
const types = vp.types;
const el = @import("elements.zig");
const tables = el.testing_tables;
const paths = @import("golden_paths");
const VNode = types.VNode;

fn json(a: std.mem.Allocator, comptime path: []const u8) !std.json.Value {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(vp.platform.io(), path, a, .limited(4 << 20));
    return std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
}

fn find(list: std.json.Value, key: []const u8, name: []const u8) ?std.json.ObjectMap {
    for (list.array.items) |x| if (std.mem.eql(u8, x.object.get(key).?.string, name)) return x.object;
    return null;
}

/// What the schema calls the field of a property.
fn fieldName(comptime prop: []const u8, comptime tag: ?[]const u8) []const u8 {
    const plain = comptime vp.props.camel(prop);
    const kind = tag orelse return plain;
    if (std.mem.eql(u8, prop, "source")) return comptime vp.props.camel(kind);
    if (std.mem.eql(u8, kind, "slot")) return plain ++ "Slot";
    if (std.mem.eql(u8, kind, "string")) return plain ++ "Text";
    return plain;
}

fn checkMessage(schema: std.json.ObjectMap, name: []const u8, comptime Parts: []const type, comptime entries: anytype) !void {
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
        try t.expectEqualStrings(want.get("name").?.string, fieldName(e.prop, e.tag));
        try t.expectEqual(e.req, !want.get("optional").?.bool);
        inline for (Parts) |P| if (@hasField(P, e.prop)) {
            const F = @FieldType(P, e.prop);
            const V = if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F;
            try checkKind(schema, name, want, if (e.tag) |tag| @FieldType(V, tag) else V);
        };
    }
}

fn checkKind(schema: std.json.ObjectMap, message: []const u8, field: std.json.ObjectMap, comptime T: type) !void {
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
        try t.expectEqual(@as(i64, if (tables.prefixOf(Item) == .byte) 1 else 4), item.get("size_prefix").?.integer);
        try t.expectEqual(tables.prefixOf(Item) == .varint, field.get("element_packing") != null);
        if (Item != []const u8) try checkMessage(schema, item.get("message").?.string, &.{Item}, comptime tables.fieldsOf(Item));
        return;
    }
    try checkMessage(schema, kind.get("message").?.string, &.{T}, comptime tables.fieldsOf(T));
}

test "the tables say what the schema says" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const schema = (try json(arena.allocator(), paths.dir ++ "/../../specs/schema/elements.json")).object;
    try checkMessage(schema, "Look", &.{types.Look}, tables.look);
    try checkMessage(schema, "Own", &.{ types.Own, types.Extra }, tables.own);
    @setEvalBranchQuota(200_000);
    // Every property has a field.
    inline for (std.meta.fields(types.NodeProps)) |f| {
        if (comptime std.mem.eql(u8, f.name, "unknown_props")) continue;
        comptime var found = false;
        inline for (tables.look ++ tables.own) |e| {
            if (comptime std.mem.eql(u8, e.prop, f.name)) found = true;
        }
        if (!found) {
            std.debug.print("no field for {s}\n", .{f.name});
            return error.NoField;
        }
    }
}

const Message = struct { name: []const u8, wire: vp.encoding.WireMessage, cbor: []const u8 };

/// The trees and patches among the shared test messages.
fn shared(a: std.mem.Allocator) ![]const Message {
    const file = try json(a, paths.dir ++ "/payloads.json");
    var out: std.ArrayList(Message) = .empty;
    for (file.object.get("vectors").?.array.items) |v| {
        const kind = v.object.get("message").?.object.get("type").?.integer;
        if (kind != 2 and kind != 3) continue;
        const hex = v.object.get("cbor").?.string;
        const bytes = try std.fmt.hexToBytes(try a.alloc(u8, hex.len / 2), hex);
        try out.append(a, .{ .name = v.object.get("name").?.string, .wire = try vp.encoding.decodeMessage(a, bytes), .cbor = bytes });
    }
    return out.items;
}

fn encoded(encoder: *el.Encoder, a: std.mem.Allocator, m: vp.encoding.WireMessage) ![]const u8 {
    return switch (m) {
        .tree => |x| encoder.tree(a, &x.root),
        .patch => |x| encoder.patch(a, x.ops),
        else => unreachable,
    };
}

/// Back to the types that CBOR uses.
const Rebuild = struct {
    a: std.mem.Allocator,
    elements: []const el.Element,
    at: usize = 0,

    fn node(self: *Rebuild) !VNode {
        const e = &self.elements[self.at];
        self.at += 1;
        const kids = try self.a.alloc(VNode, e.children);
        for (kids) |*k| k.* = try self.node();
        return .{ .id = e.id, .node_type = e.node_type, .props = merged(e.look, &e.own, e.extra), .children = kids };
    }

    fn merged(look: ?*const types.Look, own: ?*const types.Own, extra: ?*const types.Extra) types.NodeProps {
        var out: types.NodeProps = .{};
        inline for (.{ look, own, extra }) |part| if (part) |p| {
            inline for (std.meta.fields(std.meta.Child(@TypeOf(p)))) |f| @field(out, f.name) = @field(p, f.name);
        };
        return out;
    }

    fn message(a: std.mem.Allocator, tree: bool, u: el.Update) !vp.encoding.WireMessage {
        var self: Rebuild = .{ .a = a, .elements = u.elements };
        if (tree) return .{ .tree = .{ .root = try self.node() } };
        const ops = try a.alloc(types.PatchOp, u.changes.len);
        for (ops, u.changes) |*op, c| {
            op.* = .{ .target = c.target, .remove = c.remove, .transition_ref = c.transition };
            if (c.look != null or c.own != null) op.set = merged(c.look, c.own, c.extra);
            if (c.insert) |i| op.children_insert = .{ .index = i, .node = try self.node() };
            if (c.remove_child) |i| op.children_remove = .{ .index = i };
            if (c.move_from) |from| op.children_move = .{ .from = from, .to = c.move_to orelse 0 };
            if (c.replace) op.replace = try self.node();
        }
        return .{ .patch = .{ .ops = ops } };
    }
};

test "the same bytes as TypeScript, and the same message back" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const golden = try json(a, paths.dir ++ "/elements.json");
    const messages = try shared(a);
    try t.expectEqual(messages.len, golden.object.get("vectors").?.array.items.len);
    for (messages) |m| {
        errdefer std.debug.print("in {s}\n", .{m.name});
        var encoder: el.Encoder = .init(t.allocator);
        defer encoder.deinit();
        const bytes = try encoded(&encoder, a, m.wire);
        try t.expectEqualStrings(find(golden.object.get("vectors").?, "name", m.name).?.get("isoform").?.string, try std.fmt.allocPrint(a, "{x}", .{bytes}));
        var decoder: el.Decoder = .{};
        const update = if (m.wire == .tree) try decoder.tree(a, bytes) else try decoder.patch(a, bytes);
        const back = try Rebuild.message(a, m.wire == .tree, update);
        try t.expectEqualSlices(u8, try vp.encoding.encodeMessage(a, m.wire), try vp.encoding.encodeMessage(a, back));
    }
}

test "damaged messages are errors" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const messages = try shared(arena.allocator());
    var work = std.heap.ArenaAllocator.init(t.allocator);
    defer work.deinit();
    var rng = std.Random.DefaultPrng.init(7);
    const r = rng.random();
    var refused: usize = 0;
    for (0..20_000) |_| {
        _ = work.reset(.retain_capacity);
        const m = messages[r.uintLessThan(usize, messages.len)];
        var encoder: el.Encoder = .init(work.allocator());
        const bytes = @constCast(try encoded(&encoder, work.allocator(), m.wire));
        for (0..1 + r.uintLessThan(usize, 3)) |_| bytes[r.uintLessThan(usize, bytes.len)] = r.int(u8);
        const cut = if (r.boolean()) bytes else bytes[0..r.uintLessThan(usize, bytes.len)];
        var decoder: el.Decoder = .{};
        _ = (if (m.wire == .tree) decoder.tree(work.allocator(), cut) else decoder.patch(work.allocator(), cut)) catch {
            refused += 1;
        };
    }
    try t.expect(refused > 10_000);
}
