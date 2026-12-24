//! Standard controls, built only from the public parts of `Ui`. An app can
//! copy any of these and change it.
const std = @import("std");
const types = @import("../core/types.zig");
const looks = @import("controls.zig");
const ui_mod = @import("ui.zig");
const Window = @import("collection.zig").Window;
const Token = @import("../core/slots.zig").TokenSlot;
const Ui = ui_mod.Ui;
const Node = ui_mod.Node;
const Props = types.NodeProps;
const states = ui_mod.states;

fn tint(comptime style: looks.Style) types.ColorRef {
    return comptime (looks.Controls{ .arena = undefined }).color(style);
}

// Each look is a constant. Making a control copies it once and fills in the rest.
const pressable: Props = .{ .direction = .row, .@"align" = .center, .interactive = .clickable, .min_height = looks.HEIGHT, .border_radius = 6 };
const button_look = look: {
    var p = pressable;
    p.role = .button;
    p.justify = .center;
    p.gap = 6;
    p.padding = .{ .axis = .{ 0, 12 } };
    p.background = tint(.button);
    p.border = .{ .width = .{ .uniform = 1 }, .color = tint(.button_border) };
    break :look p;
};
const primary_look = look: {
    var p = button_look;
    p.background = tint(.primary);
    p.border = .{ .width = .{ .uniform = 1 }, .color = tint(.primary) };
    break :look p;
};
const check_look = look: {
    var p = pressable;
    p.role = .checkbox;
    p.gap = 8;
    p.padding = .{ .axis = .{ 0, 4 } };
    p.background = tint(.item);
    break :look p;
};
const empty_mark_look: Props = .{
    .width = .{ .number = 18 },
    .height = .{ .number = 18 },
    .border_radius = 4,
    .background = tint(.field),
    .border = .{ .width = .{ .uniform = 1 }, .color = tint(.button_border) },
};
const mark_look = look: {
    var p = empty_mark_look;
    p.background = tint(.primary);
    p.border = .{ .width = .{ .uniform = 1 }, .color = tint(.primary) };
    break :look p;
};
const tab_look = look: {
    var p = pressable;
    p.role = .tab;
    p.padding = .{ .axis = .{ 0, 12 } };
    p.background = tint(.item);
    break :look p;
};
pub const field_look: Props = .{
    .role = .textbox,
    .min_height = looks.HEIGHT,
    .padding = .{ .axis = .{ 4, 8 } },
    .background = tint(.field),
    .border = .{ .width = .{ .uniform = 1 }, .color = tint(.field_border) },
    .border_radius = 6,
    .color = tint(.field_text),
};

pub fn text(ui: *Ui, content: []const u8) *Node {
    const node = ui.add(null, .text, .{ .color = .token(Token.text_primary) });
    node.props.content = content;
    return node;
}

pub fn heading(ui: *Ui, content: []const u8) *Node {
    const node = ui.add(null, .text, .{ .color = .token(Token.text_primary), .role = .heading, .weight = .bold });
    node.props.content = content;
    return node;
}

fn caption(ui: *Ui, content: []const u8, comptime color: types.ColorRef, on: []const []const u8) void {
    const p = &ui.add(null, .text, .{ .text_overflow = .ellipsis, .color = color }).props;
    p.content = content;
    p.states = on;
}

fn icon(ui: *Ui, kind: types.Icon, comptime size: f32, comptime color: types.ColorRef, on: []const []const u8) void {
    const p = &ui.add(null, .image, .{ .width = .{ .number = size }, .height = .{ .number = size }, .color = color }).props;
    p.picture = .{ .icon = kind };
    p.states = on;
}

/// Open a row or column. Close it with `ui.end()`.
pub fn row(ui: *Ui, comptime gap: f32) *Node {
    return ui.begin(null, .box, .{ .direction = .row, .@"align" = .center, .gap = gap });
}

pub fn column(ui: *Ui, comptime gap: f32) *Node {
    return ui.begin(null, .box, .{ .direction = .column, .gap = gap });
}

pub const Button = struct {
    label: []const u8,
    icon: ?types.Icon = null,
    /// The label is then only for screen readers and agents.
    icon_only: bool = false,
    primary: bool = false,
    selected: bool = false,
    disabled: bool = false,
    action: ?[]const u8 = null,
    description: ?[]const u8 = null,
};

/// Returns whether it was clicked.
pub fn button(ui: *Ui, key: anytype, o: Button) bool {
    return ui.clicked(buttonNode(ui, key, o));
}

/// The button itself, for components which change more of it.
pub fn buttonNode(ui: *Ui, key: anytype, o: Button) *Node {
    return if (o.primary)
        buttonFrom(ui, key, o, primary_look, tint(.primary_text))
    else
        buttonFrom(ui, key, o, button_look, tint(.button_text));
}

fn buttonFrom(ui: *Ui, key: anytype, o: Button, comptime look: Props, comptime color: types.ColorRef) *Node {
    const square = comptime square: {
        var p = look;
        p.width = .{ .number = looks.HEIGHT };
        p.padding = null;
        break :square p;
    };
    const bare = o.icon != null and o.icon_only;
    const node = if (bare) ui.begin(key, .box, square) else ui.begin(key, .box, look);
    defer ui.end();
    const on = states(.{ .selected = o.selected, .disabled = o.disabled });
    node.props.name = o.label;
    node.props.states = on;
    node.props.action = o.action;
    node.props.description = o.description;
    if (o.icon) |kind| icon(ui, kind, 18, color, on);
    if (!bare) caption(ui, o.label, color, on);
    return node;
}

pub const Check = struct {
    label: []const u8,
    checked: bool,
    disabled: bool = false,
    action: ?[]const u8 = null,
};

/// Returns whether it was toggled.
pub fn checkbox(ui: *Ui, key: anytype, o: Check) bool {
    return ui.clicked(checkboxNode(ui, key, o));
}

pub fn checkboxNode(ui: *Ui, key: anytype, o: Check) *Node {
    const node = ui.begin(key, .box, check_look);
    defer ui.end();
    const on = states(.{ .checked = o.checked, .disabled = o.disabled });
    node.props.name = o.label;
    node.props.states = on;
    node.props.action = o.action;
    const mark = if (o.checked) ui.begin(null, .box, mark_look) else ui.begin(null, .box, empty_mark_look);
    mark.props.states = on;
    if (o.checked) icon(ui, .check, 16, tint(.primary_text), on);
    ui.end();
    caption(ui, o.label, tint(.button_text), on);
    return node;
}

pub const Field = struct {
    name: []const u8,
    value: []const u8 = "",
    placeholder: []const u8 = "",
    description: ?[]const u8 = null,
    input_mode: ?types.InputMode = null,
    disabled: bool = false,
    invalid: bool = false,
};

/// A text field, for components which need the element itself. Ask
/// `ui.edited` and `ui.submitted` about it.
pub fn fieldNode(ui: *Ui, key: anytype, o: Field) *Node {
    const node = ui.add(key, .input, field_look);
    node.props.name = o.name;
    node.props.value = o.value;
    node.props.placeholder = o.placeholder;
    node.props.description = o.description;
    node.props.input_mode = o.input_mode;
    node.props.states = states(.{ .disabled = o.disabled, .invalid = o.invalid });
    return node;
}

/// Returns the new text after an edit. Copy it into app data.
pub fn field(ui: *Ui, key: anytype, o: Field) ?[]const u8 {
    return ui.edited(fieldNode(ui, key, o));
}

/// One choice out of a few. Returns the new choice. Arrow keys, Home and End
/// move it, and Tab goes past the other tabs.
pub fn tabs(ui: *Ui, key: anytype, name: []const u8, labels: []const []const u8, selected: usize) ?usize {
    const strip = ui.begin(key, .box, .{ .direction = .row, .gap = 4, .role = .tablist });
    defer ui.end();
    strip.props.name = name;
    if (labels.len == 0) return null;
    const last = labels.len - 1;
    const moved: ?usize = if (ui.pressed(strip, "ArrowRight")) (if (selected >= last) 0 else selected + 1) else if (ui.pressed(strip, "ArrowLeft")) (if (selected == 0) last else selected - 1) else if (ui.pressed(strip, "Home")) 0 else if (ui.pressed(strip, "End")) last else null;
    var chosen = moved;
    for (labels, 0..) |label, i| {
        const tab = ui.begin(i, .box, tab_look);
        defer ui.end();
        const on = states(.{ .selected = i == selected });
        tab.props.name = label;
        tab.props.states = on;
        tab.props.tab_index = if (i == selected) 0 else -1;
        caption(ui, label, tint(.item_text), on);
        if (moved == i) ui.focus(tab);
        if (ui.clicked(tab)) chosen = i;
    }
    return chosen;
}

pub const Number = struct {
    name: []const u8,
    value: f64,
    min: f64 = -std.math.inf(f64),
    max: f64 = std.math.inf(f64),
    step: f64 = 1,
    decimals: u8 = 0,
};

/// A number with buttons to change it. Text that is not yet a valid number
/// stays in the field while it has the focus, and app data keeps the last
/// good value. Returns the new value.
pub fn number(ui: *Ui, key: anytype, o: Number) ?f64 {
    const Draft = struct {
        text: [48]u8 = undefined,
        len: usize = 0,
        on: bool = false,

        fn value(self: *const @This(), limits: Number) ?f64 {
            const v = std.fmt.parseFloat(f64, std.mem.trim(u8, self.text[0..self.len], " ")) catch return null;
            return if (v >= limits.min and v <= limits.max) v else null;
        }
    };
    const box = ui.begin(key, .box, .{ .direction = .row, .@"align" = .center, .gap = 4, .role = .group });
    defer ui.end();
    box.props.name = o.name;
    const draft = ui.state("draft", Draft, .{});
    const typed = if (draft.on) draft.value(o) else null;
    // Something else changed the number, such as undo.
    if (typed != null and typed.? != o.value) draft.on = false;
    const shown = if (draft.on) draft.text[0..draft.len] else std.fmt.allocPrint(ui.arena, "{d:.[1]}", .{ o.value, o.decimals }) catch "";
    const input = fieldNode(ui, "value", .{ .name = o.name, .value = ui.arena.dupe(u8, shown) catch "", .input_mode = .decimal, .invalid = draft.on and typed == null });
    ui.look(input).flex = 1;
    if (draft.on and !ui.focused(input)) {
        draft.on = false;
        ui.refresh();
    }
    if (ui.edited(input)) |now| {
        if (now.len > draft.text.len) return null;
        @memcpy(draft.text[0..now.len], now);
        draft.len = now.len;
        draft.on = true;
        const v = draft.value(o) orelse return null;
        return if (v != o.value) v else null;
    }
    var step: f64 = 0;
    if (button(ui, "less", .{ .label = "Less", .icon = .minus, .icon_only = true, .disabled = o.value <= o.min })) step = -o.step;
    if (button(ui, "more", .{ .label = "More", .icon = .plus, .icon_only = true, .disabled = o.value >= o.max })) step = o.step;
    if (ui.pressed(box, "ArrowUp")) step = o.step;
    if (ui.pressed(box, "ArrowDown")) step = -o.step;
    if (step == 0) return null;
    draft.on = false;
    const v = std.math.clamp(o.value + step, o.min, o.max);
    return if (v != o.value) v else null;
}

pub const List = struct {
    name: []const u8,
    count: usize,
    row_height: f32,
};

/// The rows of a list to build now. See `list`.
pub const Rows = struct {
    ui: *Ui,
    /// Fills the space left over by default. Set `flex` to null and give it a
    /// height otherwise. It cannot take its height from the rows.
    node: *Node,
    first: usize,
    end: usize,
    state: *State,
    look: *const types.Look,

    const State = struct { window: Window = .{}, focus: ?u32 = null, inside: bool = false };

    /// Open a row. Close it with `ui.end()`. The key is the item's own ID, so
    /// that the row keeps its focus and state when the order changes.
    pub fn row(self: Rows, key: anytype, index: usize) *Node {
        const node = self.ui.begin(key, .box, .{ .role = .listitem });
        // All rows of this list share the look with its height.
        node.look = self.look;
        self.ui.extra(node).collection = .{ .position = @intCast(index + 1), .size = self.state.window.count };
        return node;
    }

    /// Close the list and handle scrolling. The wheel, touch, Page Up and
    /// Page Down move it, and it follows the keyboard focus.
    pub fn close(self: Rows) void {
        const ui = self.ui;
        const s = self.state;
        const w = &s.window;
        ui.end();
        const at = w.offset;
        const page = @max(w.pitch, w.height - w.pitch);
        if (ui.pressed(self.node, "PageDown")) w.scroll(page);
        if (ui.pressed(self.node, "PageUp")) w.scroll(-page);
        _ = ui.scrolled(self.node, &w.offset, w.limit());

        const focus = ui.host.viewer.core.focus_node;
        if (focus != s.focus or s.inside) {
            const found: ?usize = if (focus) |id| for (self.node.children.items, self.first..) |child, i| {
                if (holds(child, id)) break i;
            } else null else null;
            if (found) |i| {
                if (focus != s.focus) w.reveal(@intCast(i));
            } else if (s.inside and focus != null and focus == s.focus) {
                // Its row scrolled away. Stay in the list, for the keyboard.
                ui.focus(self.node);
            }
            s.inside = found != null;
            s.focus = focus;
        }
        if (w.offset != at) ui.refresh();
    }
};

fn holds(node: *const Node, id: u32) bool {
    if (node.id == id) return true;
    for (node.children.items) |child| if (holds(child, id)) return true;
    return false;
}

/// A list of any length with rows of one height. Only the rows on screen, and
/// two on each side for the Tab key, are built:
///
///     const rows = widgets.list(ui, "walls", .{ .name = "Walls", .count = walls.len, .row_height = 32 });
///     defer rows.close();
///     for (rows.first..rows.end) |i| {
///         _ = rows.row(walls[i].id, i);
///         defer ui.end();
///         _ = widgets.text(ui, walls[i].name);
///     }
pub fn list(ui: *Ui, key: anytype, o: List) Rows {
    const node = ui.begin(key, .scroll, .{ .flex = 1, .role = .list, .interactive = .focusable, .tab_index = -1 });
    node.props.name = o.name;
    const s = ui.state("list", Rows.State, .{});
    s.window.configure(std.math.cast(u32, o.count) orelse std.math.maxInt(u32), o.row_height, ui.size(node)[1]);
    const part = s.window.visible(2);
    node.props.scroll_top = part.scroll_top;
    ui.extra(node).extent = .{ .height = s.window.pitch * @as(f32, @floatFromInt(o.count)), .y = @floatCast(s.window.y(part.first)) };
    const look = ui.arena.create(types.Look) catch |err| look: {
        ui.fail(err);
        break :look &ui.spare_look;
    };
    look.* = .{ .direction = .row, .@"align" = .center, .gap = 8, .height = .{ .number = s.window.pitch } };
    return .{ .ui = ui, .node = node, .first = part.first, .end = part.end, .state = s, .look = look };
}
