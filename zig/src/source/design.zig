//! A layout that comes with data: ordinary elements, some of whose properties
//! follow the fields of a row. It is data as well. It can only show, so of what
//! an element can have, only what arranges and colors it is taken.
const std = @import("std");
const types = @import("../core/types.zig");
const encoding = @import("../core/encoding.zig");
const data = @import("../core/data.zig");
const Ui = @import("ui.zig").Ui;
const Reader = @import("../vendor/isoform/reader.zig").TaggedReader;
const Writer = @import("../vendor/isoform/writer.zig").TaggedWriter;
const schema = @import("../vendor/isoform/schema.zig");
const Allocator = std.mem.Allocator;

/// The most elements for one row.
const MOST = 64;

pub const Bind = struct {
    /// The ID of the element, and its property.
    node: u32,
    to: To,
    /// The number of the field in its schema.
    field: u32,
    /// For sizes: at zero, and at the largest number of all rows.
    low: f32 = 0,
    high: f32 = 100,
    /// For colors and icons: the first that has the words of the value.
    choices: []const Choice = &.{},

    pub const Choice = struct { when: []const u8, color: ?types.ColorRef = null, icon: ?types.Icon = null };

    pub const To = enum(u8) {
        /// The words for the value.
        content,
        name,
        width,
        height,
        color,
        background,
        icon,
    };
};

pub const Design = struct {
    /// For one row.
    root: types.VNode,
    binds: []const Bind = &.{},
    height: f32,
};

/// 1 the elements, as in a TREE message, 2 the bindings, 3 the height.
pub fn encode(gpa: Allocator, d: Design) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var encoder: encoding.Encoder = .init(a);
    defer encoder.deinit();
    var w: Writer = .init(gpa);
    defer w.deinit();
    try w.fieldBlob(1, .varint, try encoder.encode(a, .{ .tree = .{ .root = d.root } }));
    var all: std.ArrayList(u8) = .empty;
    for (d.binds) |b| {
        var one: Writer = .init(a);
        try one.fieldFixed(1, &std.mem.toBytes(std.mem.nativeToLittle(u32, b.node)));
        try one.fieldFixed(2, &.{@intFromEnum(b.to)});
        try one.fieldFixed(3, &std.mem.toBytes(std.mem.nativeToLittle(u32, b.field)));
        if (b.low != 0) try one.fieldFixed(4, &bits(b.low));
        if (b.high != 100) try one.fieldFixed(5, &bits(b.high));
        var choices: std.ArrayList(u8) = .empty;
        for (b.choices) |c| {
            var choice: Writer = .init(a);
            try choice.fieldBlob(1, .varint, c.when);
            if (c.color) |color| switch (color) {
                .slot => |slot| try choice.fieldFixed(2, &std.mem.toBytes(std.mem.nativeToLittle(u32, slot))),
                .literal => |s| try choice.fieldBlob(3, .varint, s),
            };
            if (c.icon) |icon| try choice.fieldFixed(4, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intFromEnum(icon))));
            try item(a, &choices, try choice.finish());
        }
        if (choices.items.len > 0) try one.fieldBlob(6, .varint, choices.items);
        try item(a, &all, try one.finish());
    }
    if (all.items.len > 0) try w.fieldBlob(2, .varint, all.items);
    try w.fieldFixed(3, &bits(d.height));
    return w.finish();
}

fn item(a: Allocator, to: *std.ArrayList(u8), bytes: []const u8) !void {
    try to.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(bytes.len))));
    try to.appendSlice(a, bytes);
}

fn number(bytes: []const u8) u32 {
    return std.math.lossyCast(u32, schema.readUInt(bytes[0..@min(8, bytes.len)]));
}

fn bits(v: f32) [4]u8 {
    return std.mem.toBytes(std.mem.nativeToLittle(u32, @bitCast(v)));
}

fn float(bytes: []const u8) !f32 {
    if (bytes.len != 4) return error.BadDesign;
    const v: f32 = @bitCast(std.mem.readInt(u32, bytes[0..4], .little));
    return if (std.math.isFinite(v) and @abs(v) <= 4000) v else error.BadDesign;
}

/// Everything in it is in `a`, and nothing of `bytes` is.
pub fn decode(a: Allocator, bytes: []const u8) !Design {
    const own = try a.dupe(u8, bytes);
    var d: Design = .{ .root = undefined, .height = 0 };
    var has = false;
    var r = try Reader.init(own, .{});
    while (try r.next()) |part| switch (part.id) {
        1 => {
            var decoder: encoding.Decoder = .{ .max_elements = MOST };
            const message = try decoder.decode(a, .tree, part.payload);
            d.root = message.tree.root;
            var left: usize = MOST;
            try tame(&d.root, &left);
            has = true;
        },
        2 => {
            var all: std.ArrayList(Bind) = .empty;
            var items = schema.Elements.init(part.payload, 4, MOST * 4);
            while (try items.next()) |bytes_| {
                var b: Bind = .{ .node = 0, .to = .content, .field = 0 };
                var known = true;
                var fields = try Reader.init(bytes_, .{});
                while (try fields.next()) |f| switch (f.id) {
                    1 => b.node = number(f.payload),
                    // One from a newer version does nothing.
                    2 => if (f.payload.len == 1) {
                        if (std.enums.fromInt(Bind.To, f.payload[0])) |to| b.to = to else known = false;
                    },
                    3 => b.field = number(f.payload),
                    4 => b.low = try float(f.payload),
                    5 => b.high = try float(f.payload),
                    6 => {
                        var choices: std.ArrayList(Bind.Choice) = .empty;
                        var each = schema.Elements.init(f.payload, 4, MOST);
                        while (try each.next()) |choice| {
                            var c: Bind.Choice = .{ .when = "" };
                            var parts = try Reader.init(choice, .{});
                            while (try parts.next()) |p| switch (p.id) {
                                1 => c.when = p.payload,
                                2 => c.color = .{ .slot = number(p.payload) },
                                3 => if (hex(p.payload)) {
                                    c.color = .{ .literal = p.payload };
                                },
                                4 => c.icon = std.enums.fromInt(types.Icon, number(p.payload)),
                                else => {},
                            };
                            try choices.append(a, c);
                        }
                        b.choices = choices.items;
                    },
                    else => {},
                };
                if (known) try all.append(a, b);
            }
            d.binds = all.items;
        },
        3 => d.height = try float(part.payload),
        else => {},
    };
    if (!has or d.height < 8 or d.height > 2000) return error.BadDesign;
    return d;
}

/// Take away all that could do more than show.
fn tame(node: *types.VNode, left: *usize) !void {
    if (left.* == 0) return error.BadDesign;
    left.* -= 1;
    switch (node.node_type) {
        .box, .text, .image, .separator => {},
        else => node.node_type = .box,
    }
    const p = node.props;
    node.props = .{};
    inline for (.{
        "direction",     "wrap",         "justify",    "align",      "gap",        "padding",   "border",     "border_radius", "corners",
        "background",    "width",        "height",     "flex",       "min_width",  "min_height", "max_width", "max_height",    "content",
        "face",          "size",         "weight",     "color",      "decoration", "text_align", "italic",    "name",          "description",
        "text_overflow", "line_height", "min_text_size",
    }) |name| @field(node.props, name) = @field(p, name);
    if (types.Picture.builtin(p.picture)) |icon| node.props.picture = .{ .icon = icon };
    for ([_]*?types.ColorRef{ &node.props.background, &node.props.color }) |color| if (color.*) |c| if (c == .literal and !hex(c.literal)) {
        color.* = null;
    };
    for ([_]*?[]const u8{ &node.props.content, &node.props.name, &node.props.description }) |text| if (text.*) |s| for (s) |b| if (b < 0x20) {
        text.* = null;
        break;
    };
    for (node.children) |*child| try tame(child, left);
}

fn hex(s: []const u8) bool {
    if (s.len != 7 and s.len != 9 or s[0] != '#') return false;
    return for (s[1..]) |b| {
        if (!std.ascii.isHex(b)) break false;
    } else true;
}

/// Add the elements for a row.
pub fn put(ui: *Ui, key: anytype, d: *const Design, all: *const data.Data, row: []const data.Value) !void {
    const node = ui.begin(key, .box, .{});
    ui.look(node).height = .{ .number = d.height };
    defer ui.end();
    try fill(ui, &d.root, d, all, row);
}

fn fill(ui: *Ui, from: *const types.VNode, d: *const Design, all: *const data.Data, row: []const data.Value) !void {
    var tree = from.*;
    tree.children = &.{};
    const p = &tree.props;
    for (d.binds) |b| if (b.node == from.id) {
        const i = for (all.fields, 0..) |f, i| {
            if (f.id == b.field) break i;
        } else continue;
        const f = &all.fields[i];
        const v = row[i];
        switch (b.to) {
            .content => p.content = try data.words(ui.arena, v, f.show, all.zone),
            .name => p.name = try data.words(ui.arena, v, f.show, all.zone),
            .width, .height => {
                const n: f64 = switch (v) {
                    .whole => |n| @floatFromInt(n),
                    .number => |n| n,
                    else => 0,
                };
                const part = if (f.most > 0 and std.math.isFinite(n)) std.math.clamp(@abs(n) / f.most, 0, 1) else 0;
                const size: types.Dimension = .{ .number = @max(0, b.low + (b.high - b.low) * @as(f32, @floatCast(part))) };
                if (b.to == .width) p.width = size else p.height = size;
            },
            .color, .background, .icon => {
                const said = try data.words(ui.arena, v, f.show, all.zone);
                const choice = for (b.choices) |c| {
                    if (std.mem.eql(u8, c.when, said)) break c;
                } else continue;
                switch (b.to) {
                    .color => p.color = choice.color orelse continue,
                    .background => p.background = choice.color orelse continue,
                    else => p.picture = .{ .icon = choice.icon orelse continue },
                }
            },
        }
    };
    if (from.node_type == .text) {
        // Nothing to say, so it takes no space.
        if (p.content == null or p.content.?.len == 0) return;
        if (p.color == null) p.color = .token(@import("../core/slots.zig").TokenSlot.text_primary);
    }
    _ = ui.beginWith(from.id, tree);
    defer ui.end();
    for (from.children) |*child| try fill(ui, child, d, all, row);
}
