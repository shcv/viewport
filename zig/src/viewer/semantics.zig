//! A small, host-independent projection for accessibility and automation.
//! Keep stable IDs and layout bounds, omit the implementation children of
//! atomic controls, and expose app-drawn surfaces by name and description.
const std = @import("std");
const types = @import("../core/types.zig");
const interaction = @import("interaction.zig");
const has = interaction.hasState;
const Node = types.RenderNode;

pub const Item = struct {
    id: u32,
    parent: ?u32,
    role: types.Role,
    collection: ?types.CollectionInfo = null,
    activatable: bool = false,
    surface: bool = false,
    name: []const u8,
    description: ?[]const u8,
    value: ?[]const u8,
    action: ?[]const u8,
    bounds: types.ComputedLayout,
    tab_index: i32,
    disabled: bool,
    invalid: bool,
    checked: bool,
    selected: bool,
    toggle: bool,
    expanded: bool,
    read_only: bool,
    multiline: bool,
    /// Hosts must not read the value out, copy it or show it.
    secret: bool = false,
    input_mode: ?types.InputMode = null,
    range: ?types.ValueRange = null,
    /// An item without a parent that a modal layer keeps from the user, with
    /// everything inside it.
    inert: bool = false,
    /// Covers what comes before it in the list, also for wheel and touch.
    raised: bool = false,
};

/// The items as JSON. Properties that are null or false are left out. "hash"
/// changes when anything else in the item does, so a host can skip the ones
/// it already shows without either side keeping count of frames.
pub fn encode(a: std.mem.Allocator, items: []const Item) ![]const u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(a, 32 + items.len * 192);
    const w = &out.writer;
    try w.writeByte('[');
    for (items, 0..) |*item, i| {
        if (i != 0) try w.writeByte(',');
        const start = out.written().len;
        try w.print("{{\"id\":{d}", .{item.id});
        inline for (std.meta.fields(Item)[1..]) |f| {
            const v = @field(item, f.name);
            const label = ",\"" ++ f.name ++ "\":";
            switch (f.type) {
                bool => if (v) try w.writeAll(label ++ "true"),
                []const u8 => {
                    try w.writeAll(label);
                    try string(w, v);
                },
                ?[]const u8 => if (v) |text| {
                    try w.writeAll(label);
                    try string(w, text);
                },
                types.ComputedLayout => {
                    try w.writeAll(label);
                    inline for (.{ "{\"x\":", ",\"y\":", ",\"width\":", ",\"height\":" }, .{ v.x, v.y, v.width, v.height }) |name, n| {
                        try w.writeAll(name);
                        if (n == @trunc(n) and @abs(n) < 1e9) try w.printInt(@as(i64, @intFromFloat(n)), 10, .lower, .{}) else try std.json.Stringify.value(n, .{}, w);
                    }
                    try w.writeByte('}');
                },
                types.Role => {
                    try w.writeAll(label);
                    try w.print("\"{t}\"", .{v});
                },
                i32 => try w.print(label ++ "{d}", .{v}),
                ?u32 => if (v) |n| try w.print(label ++ "{d}", .{n}),
                else => if (v) |other| {
                    try w.writeAll(label);
                    try std.json.Stringify.value(other, .{}, w);
                },
            }
        }
        // JavaScript numbers hold 53 bits exactly.
        try w.print(",\"hash\":{d}}}", .{std.hash.Wyhash.hash(0, out.written()[start..]) >> 11});
    }
    try w.writeByte(']');
    return out.toOwnedSlice();
}

fn string(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| if (c < 0x20 or c == '"' or c == '\\') return std.json.Stringify.encodeJsonString(text, .{}, w);
    try w.writeByte('"');
    try w.writeAll(text);
    try w.writeByte('"');
}

/// Add what is in one layer.
pub fn collect(a: std.mem.Allocator, root: *Node, inert: bool, items: *std.ArrayList(Item)) !void {
    const first = items.items.len;
    try visit(a, root, null, false, items);
    if (inert) for (items.items[first..]) |*item| {
        item.inert = item.parent == null;
    };
}

pub fn find(items: []const Item, role: types.Role, name: []const u8) ?Item {
    for (items) |item| {
        if (item.role == role and std.mem.eql(u8, item.name, name)) return item;
    }
    return null;
}

fn firstText(n: *const Node) ?[]const u8 {
    if (n.props.content) |content| return content;
    for (n.children.items) |child| if (firstText(child)) |label| return label;
    return null;
}

fn roleFor(n: *const Node) ?types.Role {
    if (n.props.role) |role| return role;
    if (n.flags().modal) return .dialog;
    if (raised(n) and n.extra.place != null) return .group;
    if (n.node_type == .input) return .textbox;
    if (n.props.interactive == .clickable) return .button;
    if (n.node_type == .canvas or (n.node_type == .image and n.props.name != null)) return .img;
    return null;
}

/// In a layer that keeps input from what is below.
fn raised(n: *const Node) bool {
    return n.layer() != 0 and !n.flags().pass_through;
}

fn visit(a: std.mem.Allocator, n: *Node, ancestor: ?u32, disabled: bool, out: *std.ArrayList(Item)) std.mem.Allocator.Error!void {
    var parent = ancestor;
    const suppressed = disabled or interaction.disabled(n);
    if (roleFor(n)) |role| {
        const p = &n.props;
        const label = p.name orelse n.extra.text_alt orelse firstText(n) orelse p.placeholder orelse "";
        try out.append(a, .{
            .id = n.id,
            .parent = ancestor,
            .role = role,
            .collection = n.extra.collection,
            .activatable = p.interactive == .clickable,
            .surface = n.node_type == .canvas,
            .name = label,
            .description = p.description,
            .value = p.value,
            .action = p.action,
            .bounds = n.computed_layout orelse .{},
            .tab_index = if (suppressed or !interaction.focusable(n)) -1 else p.tab_index orelse 0,
            .disabled = suppressed,
            .invalid = has(n, "invalid"),
            .checked = has(n, "checked"),
            .selected = has(n, "selected"),
            .toggle = n.flags().toggle,
            .expanded = has(n, "expanded"),
            .read_only = has(n, "read-only"),
            .multiline = n.flags().multiline and !n.flags().secret,
            .secret = n.flags().secret,
            .input_mode = p.input_mode,
            .range = n.extra.range,
            .raised = raised(n),
        });
        parent = n.id;
        switch (role) {
            .group, .tablist, .listbox, .menu, .dialog, .grid, .rowgroup, .row, .tree, .treeitem, .list, .listitem, .gridcell, .rowheader, .columnheader => {},
            else => return,
        }
    }
    for (n.children.items) |child| {
        if (n.node_type == .canvas and child.id == 0) continue;
        try visit(a, child, parent, suppressed, out);
    }
}

test "encoded items hold what the plain JSON does, and the hash follows any change" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var item: Item = .{
        .id = 7,
        .parent = 3,
        .role = .slider,
        .collection = .{ .rows = 4, .sort = .ascending },
        .activatable = true,
        .name = "Say \"hi\"\n\\ に",
        .description = null,
        .value = "8' 0\"",
        .action = "go",
        .bounds = .{ .x = -3, .y = 0.1, .width = 80, .height = 32.5 },
        .tab_index = -1,
        .disabled = false,
        .invalid = true,
        .checked = false,
        .selected = false,
        .toggle = false,
        .expanded = true,
        .read_only = false,
        .multiline = false,
        .range = .{ .min = 0, .max = 1, .step = 0.1, .value = 0.5 },
    };
    const Json = std.json.Value;
    const before = try std.json.parseFromSliceLeaky(Json, a, try encode(a, &.{ item, item }), .{});
    try t.expectEqual(@as(usize, 2), before.array.items.len);
    const got = before.array.items[0].object;
    const plain = (try std.json.parseFromSliceLeaky(Json, a, try std.json.Stringify.valueAlloc(a, item, .{}), .{})).object;
    for (plain.keys(), plain.values()) |key, want| {
        if (want == .null or (want == .bool and !want.bool)) {
            try t.expect(!got.contains(key));
        } else {
            try t.expectEqualStrings(try std.json.Stringify.valueAlloc(a, want, .{}), try std.json.Stringify.valueAlloc(a, got.get(key).?, .{}));
        }
    }
    const hash = got.get("hash").?.integer;
    try t.expectEqual(hash, before.array.items[1].object.get("hash").?.integer);
    item.checked = true;
    const after = try std.json.parseFromSliceLeaky(Json, a, try encode(a, &.{item}), .{});
    try t.expect(hash != after.array.items[0].object.get("hash").?.integer);
}
