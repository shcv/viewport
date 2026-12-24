//! TREE and PATCH in Isoform's tagged form, beside CBOR for comparison.
//! See ../../src/protocol/variants/isoform/backend.ts, which gives the same
//! bytes, and ../../specs/schema/elements.json, which describes them.
//!
//! The tables below give each property its field number. Everything else
//! follows from the types, and a test compares the result with the schema.
//! Decoding gives the viewer's own structures: looks once, and elements that
//! point at them. Text points into the payload.
const std = @import("std");
const isoform = @import("isoform");
const vp = @import("viewport");
const types = vp.types;
const Allocator = std.mem.Allocator;
const Look = types.Look;
const Own = types.Own;
const Extra = types.Extra;

/// `tag` picks one kind of value of a property that takes several.
const Entry = struct { id: u32, prop: []const u8, tag: ?[]const u8 = null, req: bool = false };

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
};

/// Properties of `types.Own` and `types.Extra`.
const own_fields = [_]Entry{
    .{ .id = 1, .prop = "content" },
    .{ .id = 2, .prop = "name" },
    .{ .id = 3, .prop = "value" },
    .{ .id = 4, .prop = "states" },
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
    .{ .id = 15, .prop = "toggle" },
    .{ .id = 16, .prop = "placeholder" },
    .{ .id = 17, .prop = "multiline" },
    .{ .id = 18, .prop = "input_mode" },
    .{ .id = 19, .prop = "preserve_focus" },
    .{ .id = 20, .prop = "secret" },
    .{ .id = 21, .prop = "max_length" },
    .{ .id = 22, .prop = "collection" },
    .{ .id = 23, .prop = "range" },
    .{ .id = 24, .prop = "rules" },
    .{ .id = 25, .prop = "text_alt" },
    .{ .id = 26, .prop = "extent" },
    .{ .id = 27, .prop = "schema" },
    .{ .id = 28, .prop = "style" },
};

const SplitRange = @typeInfo(@FieldType(types.ValueRange, "split")).optional.child;

/// The message a struct travels as.
fn fieldsOf(comptime T: type) []const Entry {
    return comptime switch (T) {
        Look => &look_fields,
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
        types.TextRun => &[_]Entry{
            .{ .id = 1, .prop = "text", .req = true },
            .{ .id = 2, .prop = "color", .tag = "literal" },
            .{ .id = 3, .prop = "color", .tag = "slot" },
            .{ .id = 4, .prop = "weight" },
            .{ .id = 5, .prop = "italic" },
            .{ .id = 6, .prop = "decoration" },
        },
        types.CollectionInfo => &[_]Entry{
            .{ .id = 1, .prop = "rows" },
            .{ .id = 2, .prop = "columns" },
            .{ .id = 3, .prop = "row" },
            .{ .id = 4, .prop = "column" },
            .{ .id = 5, .prop = "level" },
            .{ .id = 6, .prop = "position" },
            .{ .id = 7, .prop = "size" },
            .{ .id = 8, .prop = "active" },
            .{ .id = 9, .prop = "controls" },
            .{ .id = 10, .prop = "sort" },
            .{ .id = 11, .prop = "branch" },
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
        else => @compileError("no message for " ++ @typeName(T)),
    };
}

/// Bytes before each item of a list, for its size.
fn prefixOf(comptime T: type) type {
    return switch (T) {
        []const u8, types.SizeRule => u8,
        types.TextRun => u32,
        else => @compileError("no list of " ++ @typeName(T)),
    };
}

/// The integer that a value of fixed size travels as, or null.
fn Bits(comptime T: type) ?type {
    if (T == types.FontWeight) return u16;
    return switch (@typeInfo(T)) {
        .bool, .@"enum" => u8,
        .int, .float => std.meta.Int(.unsigned, @bitSizeOf(T)),
        else => null,
    };
}

pub const Error = error{ Missing, WrongForm, NoSuchLook, NoSuchElement, OutOfRange, TooLong } || isoform.Malformed || Allocator.Error;

// ── Encoding ───────────────────────────────────────────────────────

const Writer = isoform.TaggedWriter;

fn put(w: *Writer, id: u32, v: anytype) anyerror!void {
    const T = @TypeOf(v);
    const a = w.allocator;
    if (comptime Bits(T)) |B| {
        const bits: B = switch (@typeInfo(T)) {
            .bool => @intFromBool(v),
            .@"enum" => @intCast(@intFromEnum(v)),
            else => @bitCast(v),
        };
        return w.fieldFixed(id, std.mem.asBytes(&std.mem.nativeToLittle(B, bits)));
    }
    if (T == []const u8) return w.fieldBlob(id, .varint, v);
    if (T == types.Spacing) return w.fieldBlob(id, .varint, switch (v) {
        .uniform => |n| std.mem.asBytes(&n),
        inline else => |list| std.mem.asBytes(&list),
    });
    if (@typeInfo(T) == .pointer) {
        const Item = std.meta.Child(T);
        var out: std.ArrayList(u8) = .empty;
        for (v) |item| try appendItem(a, &out, prefixOf(Item), if (Item == []const u8) item else try message(a, &.{&item}));
        return w.fieldBlob(id, .varint, out.items);
    }
    return w.fieldBlob(id, .varint, try message(a, &.{&v}));
}

fn appendItem(a: Allocator, out: *std.ArrayList(u8), comptime Prefix: type, bytes: []const u8) !void {
    const size = std.mem.nativeToLittle(Prefix, std.math.cast(Prefix, bytes.len) orelse return error.TooLong);
    try out.appendSlice(a, std.mem.asBytes(&size));
    try out.appendSlice(a, bytes);
}

/// `parts` are pointers to the structs that hold the message's properties.
fn message(a: Allocator, parts: anytype) anyerror![]const u8 {
    const First = std.meta.Child(@TypeOf(parts[0]));
    return fieldsFrom(a, if (First == Own) &own_fields else fieldsOf(First), parts);
}

fn fieldsFrom(a: Allocator, comptime entries: []const Entry, parts: anytype) anyerror![]const u8 {
    var w: Writer = .init(a);
    inline for (entries) |e| {
        inline for (parts) |part| if (@hasField(std.meta.Child(@TypeOf(part)), e.prop)) {
            const T = std.meta.Child(@TypeOf(part));
            const v = @field(part, e.prop);
            const set = if (@typeInfo(@TypeOf(v)) == .optional) v else @as(?@TypeOf(v), v);
            // Most collection fields are zero, meaning unspecified.
            const unspecified = T == types.CollectionInfo and std.meta.eql(v, comptime std.meta.fieldInfo(T, @field(std.meta.FieldEnum(T), e.prop)).defaultValue().?);
            if (!unspecified) if (set) |x| {
                if (e.tag) |tag| {
                    if (x == @field(std.meta.Tag(@TypeOf(x)), tag)) try put(&w, e.id, @field(x, tag));
                } else try put(&w, e.id, x);
            };
        };
    }
    return w.list.items;
}

/// One connection, in one direction. Remembers the looks sent.
pub const Encoder = struct {
    looks: std.StringHashMapUnmanaged(u16) = .empty,
    /// Holds the keys of `looks`.
    arena: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator) Encoder {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Encoder) void {
        self.arena.deinit();
    }

    const Parts = struct { looks: std.ArrayList(u8) = .empty, elements: std.ArrayList(u8) = .empty, changes: std.ArrayList(u8) = .empty };

    pub fn tree(self: *Encoder, a: Allocator, root: *const types.VNode) ![]const u8 {
        self.looks = .empty;
        _ = self.arena.reset(.retain_capacity);
        var parts: Parts = .{};
        try self.add(a, &parts, root);
        return finish(a, &parts);
    }

    pub fn patch(self: *Encoder, a: Allocator, ops: []const types.PatchOp) ![]const u8 {
        var parts: Parts = .{};
        for (ops) |*op| {
            var w: Writer = .init(a);
            try put(&w, 1, op.target);
            if (op.set) |*set| {
                const look = try fieldsFrom(a, &look_fields, .{set});
                const own = try fieldsFrom(a, &own_fields, .{set});
                if (look.len > 0) try w.fieldBlob(2, .varint, look);
                if (own.len > 0) try w.fieldBlob(3, .varint, own);
            }
            if (op.children_insert) |*c| {
                try put(&w, 4, c.index);
                try self.add(a, &parts, &c.node);
            }
            if (op.children_remove) |c| try put(&w, 5, c.index);
            if (op.children_move) |c| {
                try put(&w, 6, c.from);
                try put(&w, 7, c.to);
            }
            if (op.remove) try put(&w, 8, true);
            if (op.replace) |*node| {
                try put(&w, 9, true);
                try self.add(a, &parts, node);
            }
            if (op.transition_ref) |ref| try put(&w, 10, ref);
            try appendItem(a, &parts.changes, u32, w.list.items);
        }
        return finish(a, &parts);
    }

    fn finish(a: Allocator, parts: *const Parts) ![]const u8 {
        var w: Writer = .init(a);
        if (parts.looks.items.len > 0) try w.fieldBlob(1, .varint, parts.looks.items);
        if (parts.elements.items.len > 0) try w.fieldBlob(2, .varint, parts.elements.items);
        if (parts.changes.items.len > 0) try w.fieldBlob(3, .varint, parts.changes.items);
        return w.list.items;
    }

    fn add(self: *Encoder, a: Allocator, parts: *Parts, node: *const types.VNode) !void {
        var w: Writer = .init(a);
        try put(&w, 1, node.id);
        try put(&w, 2, node.node_type);
        const look = try fieldsFrom(a, &look_fields, .{&node.props});
        if (look.len > 0) {
            const known = try self.looks.getOrPut(self.arena.allocator(), look);
            if (!known.found_existing) {
                known.key_ptr.* = try self.arena.allocator().dupe(u8, look);
                known.value_ptr.* = std.math.cast(u16, self.looks.count() - 1) orelse return error.TooLong;
                try appendItem(a, &parts.looks, u16, look);
            }
            try put(&w, 3, known.value_ptr.*);
        }
        if (node.children.len > 0) try put(&w, 4, @as(u32, @intCast(node.children.len)));
        const own = try fieldsFrom(a, &own_fields, .{&node.props});
        if (own.len > 0) try w.fieldBlob(5, .varint, own);
        try appendItem(a, &parts.elements, u32, w.list.items);
        for (node.children) |*child| try self.add(a, parts, child);
    }
};

// ── Decoding ───────────────────────────────────────────────────────

const budgets: isoform.Budgets = .{ .max_message_size = 64 << 20 };

pub const Element = struct {
    id: u32,
    node_type: types.NodeType,
    look: *const Look = &types.no_look,
    /// How many of the elements after it are its children, not counting theirs.
    children: u32 = 0,
    own: Own = .{},
    extra: ?*Extra = null,
};

pub const Change = struct {
    target: u32,
    look: ?*const Look = null,
    own: ?*const Own = null,
    extra: ?*const Extra = null,
    insert: ?u32 = null,
    remove_child: ?u32 = null,
    move_from: ?u32 = null,
    move_to: ?u32 = null,
    remove: bool = false,
    replace: bool = false,
    transition: ?u32 = null,
};

pub const Update = struct { elements: []const Element = &.{}, changes: []const Change = &.{} };

fn get(comptime T: type, a: Allocator, field: isoform.Field) Error!?T {
    const bytes = field.payload;
    if (comptime Bits(T)) |B| {
        if (field.hint != comptime @field(isoform.WireHint, std.fmt.comptimePrint("fix{d}", .{@sizeOf(B)}))) return error.WrongForm;
        const bits = std.mem.readInt(B, bytes[0..@sizeOf(B)], .little);
        return switch (@typeInfo(T)) {
            .bool => bits != 0,
            // A name this build does not know leaves the property unset.
            .@"enum" => std.enums.fromInt(T, bits),
            else => @bitCast(bits),
        };
    }
    if (field.hint != .len_varint) return error.WrongForm;
    if (T == []const u8) return try utf8(bytes);
    if (T == types.Spacing) return switch (bytes.len) {
        4 => .{ .uniform = float(bytes[0..4]) },
        8 => .{ .axis = .{ float(bytes[0..4]), float(bytes[4..8]) } },
        16 => .{ .sides = .{ float(bytes[0..4]), float(bytes[4..8]), float(bytes[8..12]), float(bytes[12..16]) } },
        else => error.WrongForm,
    };
    if (@typeInfo(T) == .pointer) {
        const Item = std.meta.Child(T);
        var out: std.ArrayList(Item) = .empty;
        var it: Items(prefixOf(Item)) = .{ .bytes = bytes };
        while (try it.next()) |item| try out.append(a, if (Item == []const u8) try utf8(item) else try read(Item, a, item));
        return out.items;
    }
    return try read(T, a, bytes);
}

fn utf8(bytes: []const u8) Error![]const u8 {
    return if (std.unicode.utf8ValidateSlice(bytes)) bytes else error.WrongForm;
}

fn float(b: *const [4]u8) f32 {
    return @bitCast(std.mem.readInt(u32, b, .little));
}

fn Items(comptime Prefix: type) type {
    return struct {
        bytes: []const u8,

        fn next(self: *@This()) Error!?[]const u8 {
            if (self.bytes.len == 0) return null;
            if (self.bytes.len < @sizeOf(Prefix)) return error.Truncated;
            const size = std.mem.readInt(Prefix, self.bytes[0..@sizeOf(Prefix)], .little);
            const rest = self.bytes[@sizeOf(Prefix)..];
            if (size > rest.len) return error.Truncated;
            self.bytes = rest[size..];
            return rest[0..size];
        }
    };
}

/// Set the property that `field` holds, if `out` has it.
fn assign(comptime e: Entry, a: Allocator, out: anytype, field: isoform.Field) Error!void {
    const F = @FieldType(std.meta.Child(@TypeOf(out)), e.prop);
    const V = if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F;
    if (e.tag) |tag| {
        if (try get(@FieldType(V, tag), a, field)) |v| @field(out, e.prop) = @unionInit(V, tag, v);
    } else if (try get(V, a, field)) |v| @field(out, e.prop) = v;
}

fn read(comptime T: type, a: Allocator, bytes: []const u8) Error!T {
    const entries = comptime fieldsOf(T);
    var out: T = undefined;
    inline for (std.meta.fields(T)) |f| if (f.defaultValue()) |v| {
        @field(out, f.name) = v;
    };
    comptime var needed: u64 = 0;
    comptime for (entries) |e| if (e.req) {
        needed |= 1 << e.id;
    };
    var seen: u64 = 0;
    var r = try isoform.TaggedReader.init(bytes, budgets);
    while (try r.next()) |field| switch (field.id) {
        inline 1...entries.len => |id| {
            try assign(entries[id - 1], a, &out, field);
            seen |= 1 << id;
        },
        else => {},
    };
    if (seen & needed != needed) return error.Missing;
    // One of the kinds of source.
    if (T == types.SizeRule and seen & 0b111_1000 == 0) return error.Missing;
    return out;
}

fn readOwn(a: Allocator, bytes: []const u8, own: *Own, extra: *?*Extra) Error!void {
    var r = try isoform.TaggedReader.init(bytes, budgets);
    while (try r.next()) |field| switch (field.id) {
        inline 1...own_fields.len => |id| {
            const e = own_fields[id - 1];
            if (@hasField(Own, e.prop)) try assign(e, a, own, field) else {
                if (extra.* == null) {
                    extra.* = try a.create(Extra);
                    extra.*.?.* = .{};
                }
                try assign(e, a, extra.*.?, field);
            }
        },
        else => {},
    };
}

/// One connection, in one direction. Keeps the looks received, whose text
/// points into payloads: keep those as long as the tree.
pub const Decoder = struct {
    looks: std.ArrayList(*const Look) = .empty,

    pub fn tree(self: *Decoder, a: Allocator, payload: []const u8) Error!Update {
        self.looks = .empty;
        const out = try self.update(a, payload);
        if (out.changes.len != 0) return error.WrongForm;
        if (try skip(out.elements, 0) != out.elements.len) return error.NoSuchElement;
        return out;
    }

    pub fn patch(self: *Decoder, a: Allocator, payload: []const u8) Error!Update {
        const out = try self.update(a, payload);
        var at: usize = 0;
        for (out.changes) |c| {
            if (c.insert != null) at = try skip(out.elements, at);
            if (c.replace) at = try skip(out.elements, at);
        }
        if (at != out.elements.len) return error.NoSuchElement;
        return out;
    }

    fn update(self: *Decoder, a: Allocator, payload: []const u8) Error!Update {
        var out: Update = .{};
        var r = try isoform.TaggedReader.init(payload, budgets);
        while (try r.next()) |field| switch (field.id) {
            1 => {
                var it: Items(u16) = .{ .bytes = field.payload };
                while (try it.next()) |bytes| {
                    const look = try a.create(Look);
                    look.* = try read(Look, a, bytes);
                    try self.looks.append(a, look);
                }
            },
            2 => {
                var list: std.ArrayList(Element) = .empty;
                var it: Items(u32) = .{ .bytes = field.payload };
                while (try it.next()) |bytes| try list.append(a, try self.element(a, bytes));
                out.elements = list.items;
            },
            3 => {
                var list: std.ArrayList(Change) = .empty;
                var it: Items(u32) = .{ .bytes = field.payload };
                while (try it.next()) |bytes| try list.append(a, try change(a, bytes));
                out.changes = list.items;
            },
            else => {},
        };
        return out;
    }

    fn element(self: *Decoder, a: Allocator, bytes: []const u8) Error!Element {
        var out: Element = .{ .id = 0, .node_type = .box };
        var seen: u8 = 0;
        var r = try isoform.TaggedReader.init(bytes, budgets);
        while (try r.next()) |field| {
            switch (field.id) {
                1 => out.id = (try get(u32, a, field)).?,
                2 => out.node_type = try get(types.NodeType, a, field) orelse return error.OutOfRange,
                3 => {
                    const number = (try get(u16, a, field)).?;
                    if (number >= self.looks.items.len) return error.NoSuchLook;
                    out.look = self.looks.items[number];
                },
                4 => out.children = (try get(u32, a, field)).?,
                5 => try readOwn(a, field.payload, &out.own, &out.extra),
                else => continue,
            }
            seen |= @as(u8, 1) << @intCast(field.id);
        }
        if (seen & 0b110 != 0b110) return error.Missing;
        return out;
    }

    fn change(a: Allocator, bytes: []const u8) Error!Change {
        var out: Change = .{ .target = 0 };
        var target = false;
        var r = try isoform.TaggedReader.init(bytes, budgets);
        while (try r.next()) |field| switch (field.id) {
            1 => {
                out.target = (try get(u32, a, field)).?;
                target = true;
            },
            2 => {
                const look = try a.create(Look);
                look.* = try read(Look, a, field.payload);
                out.look = look;
            },
            3 => {
                const own = try a.create(Own);
                own.* = .{};
                var extra: ?*Extra = null;
                try readOwn(a, field.payload, own, &extra);
                out.own = own;
                out.extra = extra;
            },
            4 => out.insert = try get(u32, a, field),
            5 => out.remove_child = try get(u32, a, field),
            6 => out.move_from = try get(u32, a, field),
            7 => out.move_to = try get(u32, a, field),
            8 => out.remove = (try get(bool, a, field)).?,
            9 => out.replace = (try get(bool, a, field)).?,
            10 => out.transition = try get(u32, a, field),
            else => {},
        };
        if (!target) return error.Missing;
        return out;
    }
};

/// The end of the element at `start` and all that is in it.
fn skip(elements: []const Element, start: usize) Error!usize {
    var left: u64 = 1;
    var at = start;
    while (left > 0) : (at += 1) {
        if (at >= elements.len) return error.NoSuchElement;
        left += elements[at].children;
        left -= 1;
    }
    return at;
}

test {
    _ = @import("elements_test.zig");
}

pub const testing_tables = .{ .look = look_fields, .own = own_fields, .fieldsOf = fieldsOf, .Bits = Bits, .prefixOf = prefixOf };
