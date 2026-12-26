//! A small, host-independent projection for accessibility and automation.
//! Keep stable IDs and layout bounds, omit the implementation children of
//! atomic controls, and expose app-drawn surfaces by name and description.
const std = @import("std");
const types = @import("../core/types.zig");
const interaction = @import("interaction.zig");
const text_runs = @import("../core/text_runs.zig");
const has = interaction.hasState;
const Node = types.RenderNode;

pub const Item = struct {
    id: u32,
    parent: ?u32,
    /// Null for plain text, which is "text" in JSON.
    role: ?types.Role,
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
                ?types.Role => {
                    try w.writeAll(label);
                    try w.print("\"{s}\"", .{if (v) |role| @tagName(role) else "text"});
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
    try visit(a, root, null, "", false, items);
    if (inert) for (items.items[first..]) |*item| {
        item.inert = item.parent == null;
    };
}

pub fn find(items: []const Item, role: ?types.Role, name: []const u8) ?Item {
    for (items) |item| {
        if (item.role == role and std.mem.eql(u8, item.name, name)) return item;
    }
    return null;
}

fn content(a: std.mem.Allocator, n: *const Node) !?[]const u8 {
    return if (n.extra.runs != null) try text_runs.textOf(a, n) else n.props.content;
}

fn firstText(a: std.mem.Allocator, n: *const Node) !?[]const u8 {
    if (try content(a, n)) |words| return words;
    for (n.children.items) |child| if (try firstText(a, child)) |label| return label;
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

/// Text that is only there to be read. Not what the element around it, or the
/// item before it, says already.
fn plainText(a: std.mem.Allocator, n: *const Node, parent: ?u32, around: []const u8, items: []const Item) !?[]const u8 {
    if (n.node_type != .text) return null;
    const words = std.mem.trim(u8, n.extra.text_alt orelse try content(a, n) orelse return null, " \t\r\n");
    if (words.len == 0 or std.mem.eql(u8, words, around)) return null;
    if (items.len > 0) {
        const last = items[items.len - 1];
        if (last.parent == parent) for ([_]?[]const u8{ last.name, last.description, last.value }) |said| {
            if (said) |s| if (std.mem.eql(u8, words, s)) return null;
        };
    }
    return words;
}

fn visit(a: std.mem.Allocator, n: *Node, ancestor: ?u32, around: []const u8, disabled: bool, out: *std.ArrayList(Item)) std.mem.Allocator.Error!void {
    var parent = ancestor;
    var name = around;
    const suppressed = disabled or interaction.disabled(n);
    if (roleFor(n)) |role| {
        const p = &n.props;
        const label = p.name orelse n.extra.text_alt orelse try firstText(a, n) orelse p.placeholder orelse "";
        // A label just before its field is the field's name.
        if (out.items.len > 0) {
            const last = out.items[out.items.len - 1];
            if (last.role == null and last.parent == ancestor and std.mem.eql(u8, last.name, label)) _ = out.pop();
        }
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
        name = label;
        switch (role) {
            .group, .tablist, .listbox, .menu, .dialog, .grid, .rowgroup, .row, .tree, .treeitem, .list, .listitem, .gridcell, .rowheader, .columnheader => {},
            else => return,
        }
    } else if (try plainText(a, n, ancestor, around, out.items)) |words| try out.append(a, .{
        .id = n.id,
        .parent = ancestor,
        .role = null,
        .name = words,
        .description = n.props.description,
        .value = null,
        .action = null,
        .bounds = n.computed_layout orelse .{},
        .tab_index = -1,
        .disabled = suppressed,
        .invalid = false,
        .checked = false,
        .selected = false,
        .toggle = false,
        .expanded = false,
        .read_only = false,
        .multiline = false,
    });
    for (n.children.items) |child| {
        if (n.node_type == .canvas and child.id == 0) continue;
        try visit(a, child, parent, name, suppressed, out);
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

test "plain text is there to be read, once" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const embedded = @import("embedded.zig");
    var v = try embedded.Viewer.init(a);
    const word = struct {
        fn node(id: u32, props: types.NodeProps) types.VNode {
            return .{ .id = id, .node_type = .text, .props = props, .children = &.{} };
        }
    }.node;
    var label = [_]types.VNode{word(11, .{ .content = "OK" })};
    var cells = [_]types.VNode{ word(21, .{ .content = "Bolt" }), word(22, .{ .content = "in stock" }) };
    var kids = [_]types.VNode{
        word(2, .{ .runs = &.{ .{ .text = "3 parts " }, .{ .text = "chosen" } } }),
        word(3, .{ .content = " " }),
        word(4, .{ .content = "Width" }),
        .{ .id = 5, .node_type = .input, .props = .{ .name = "Width", .description = "Too wide" }, .children = &.{} },
        word(6, .{ .content = "Too wide" }),
        .{ .id = 10, .node_type = .box, .props = .{ .role = .button }, .children = &label },
        .{ .id = 20, .node_type = .box, .props = .{ .role = .row }, .children = &cells },
    };
    var f = v.begin(a, null, 300, 200);
    try f.layoutRoot(.{ .id = 1, .node_type = .box, .props = .{}, .children = &kids });
    const items = (try f.snapshot()).nodes;
    const want = [_]struct { ?types.Role, []const u8 }{ .{ null, "3 parts chosen" }, .{ .textbox, "Width" }, .{ .button, "OK" }, .{ .row, "Bolt" }, .{ null, "in stock" } };
    try t.expectEqual(want.len, items.len);
    for (want, items) |w, got| {
        try t.expectEqual(w[0], got.role);
        try t.expectEqualStrings(w[1], got.name);
    }
    try t.expectEqual(@as(?u32, 20), items[4].parent);
}
