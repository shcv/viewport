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
    input_mode: ?types.InputMode = null,
    range: ?types.ValueRange = null,
};

pub fn collect(a: std.mem.Allocator, root: ?*Node) ![]const Item {
    var items: std.ArrayList(Item) = .empty;
    errdefer items.deinit(a);
    if (root) |node| try visit(a, node, null, false, &items);
    return items.toOwnedSlice(a);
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
    if (n.node_type == .input) return .textbox;
    if (n.props.interactive == .clickable) return .button;
    if (n.node_type == .canvas or (n.node_type == .image and n.props.alt_text != null)) return .img;
    return null;
}

fn visit(a: std.mem.Allocator, n: *Node, ancestor: ?u32, disabled: bool, out: *std.ArrayList(Item)) std.mem.Allocator.Error!void {
    var parent = ancestor;
    const suppressed = disabled or interaction.disabled(n);
    if (roleFor(n)) |role| {
        const p = n.props;
        const label = p.name orelse p.alt_text orelse p.text_alt orelse firstText(n) orelse p.placeholder orelse "";
        try out.append(a, .{
            .id = n.id,
            .parent = ancestor,
            .role = role,
            .collection = p.collection,
            .activatable = p.interactive == .clickable,
            .surface = p.surface orelse false,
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
            .toggle = p.toggle orelse false,
            .expanded = has(n, "expanded"),
            .read_only = has(n, "read-only"),
            .multiline = p.multiline orelse false,
            .input_mode = p.input_mode,
            .range = p.range,
        });
        parent = n.id;
        switch (role) {
            .group, .tablist, .listbox, .menu, .dialog, .grid, .rowgroup, .row, .tree, .treeitem, .list, .listitem, .gridcell, .rowheader, .columnheader => {},
            else => return,
        }
    }
    for (n.children.items) |child| {
        if (n.props.surface == true and child.id == 0) continue;
        try visit(a, child, parent, suppressed, out);
    }
}
