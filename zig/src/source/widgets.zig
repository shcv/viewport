//! Standard controls, built only from the public parts of `Ui`. An app can
//! copy any of these and change it.
const std = @import("std");
const types = @import("../core/types.zig");
const looks = @import("controls.zig");
const ui_mod = @import("ui.zig");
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
    p.border = .{ .width = 1, .color = tint(.button_border) };
    break :look p;
};
const primary_look = look: {
    var p = button_look;
    p.background = tint(.primary);
    p.border = .{ .width = 1, .color = tint(.primary) };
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
    .border = .{ .width = 1, .color = tint(.button_border) },
};
const mark_look = look: {
    var p = empty_mark_look;
    p.background = tint(.primary);
    p.border = .{ .width = 1, .color = tint(.primary) };
    break :look p;
};
const tab_look = look: {
    var p = pressable;
    p.role = .tab;
    p.padding = .{ .axis = .{ 0, 12 } };
    p.background = tint(.item);
    break :look p;
};
const field_look: Props = .{
    .role = .textbox,
    .min_height = looks.HEIGHT,
    .padding = .{ .axis = .{ 4, 8 } },
    .background = tint(.field),
    .border = .{ .width = 1, .color = tint(.field_border) },
    .border_radius = 6,
    .color = tint(.field_text),
};

pub fn text(ui: *Ui, content: []const u8) *Node {
    const node = ui.add(null, .text, .{ .color = .token(Token.text_primary) });
    node.props.content = content;
    return node;
}

pub fn heading(ui: *Ui, content: []const u8) *Node {
    const node = text(ui, content);
    node.props.role = .heading;
    node.props.weight = .bold;
    return node;
}

fn caption(ui: *Ui, content: []const u8, color: types.ColorRef, on: []const []const u8) void {
    const p = &ui.add(null, .text, .{ .text_overflow = .ellipsis }).props;
    p.content = content;
    p.color = color;
    p.states = on;
}

fn icon(ui: *Ui, kind: types.Icon, size: f32, color: types.ColorRef, on: []const []const u8) void {
    const p = &ui.add(null, .image, .{}).props;
    p.width = .{ .number = size };
    p.height = .{ .number = size };
    p.icon = kind;
    p.color = color;
    p.states = on;
}

/// Open a row or column. Close it with `ui.end()`.
pub fn row(ui: *Ui, gap: f32) *Node {
    const node = ui.begin(null, .box, .{ .direction = .row, .@"align" = .center });
    node.props.gap = gap;
    return node;
}

pub fn column(ui: *Ui, gap: f32) *Node {
    const node = ui.begin(null, .box, .{ .direction = .column });
    node.props.gap = gap;
    return node;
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
    const node = if (o.primary) ui.begin(key, .box, primary_look) else ui.begin(key, .box, button_look);
    defer ui.end();
    const on = states(.{ .selected = o.selected, .disabled = o.disabled });
    node.props.name = o.label;
    node.props.states = on;
    node.props.action = o.action;
    node.props.description = o.description;
    const color = if (o.primary) tint(.primary_text) else tint(.button_text);
    if (o.icon) |kind| {
        icon(ui, kind, 18, color, on);
        if (o.icon_only) {
            node.props.width = .{ .number = looks.HEIGHT };
            node.props.padding = null;
            return ui.clicked(node);
        }
    }
    caption(ui, o.label, color, on);
    return ui.clicked(node);
}

pub const Check = struct {
    label: []const u8,
    checked: bool,
    disabled: bool = false,
    action: ?[]const u8 = null,
};

/// Returns whether it was toggled.
pub fn checkbox(ui: *Ui, key: anytype, o: Check) bool {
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
    return ui.clicked(node);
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
    const list = ui.begin(key, .box, .{ .direction = .row, .gap = 4, .role = .tablist });
    defer ui.end();
    list.props.name = name;
    if (labels.len == 0) return null;
    const last = labels.len - 1;
    const moved: ?usize = if (ui.pressed(list, "ArrowRight")) (if (selected >= last) 0 else selected + 1) else if (ui.pressed(list, "ArrowLeft")) (if (selected == 0) last else selected - 1) else if (ui.pressed(list, "Home")) 0 else if (ui.pressed(list, "End")) last else null;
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
    input.props.flex = 1;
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
