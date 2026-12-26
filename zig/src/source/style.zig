//! How the standard controls look. Controls name their parts, and a `Style` has
//! a look for each. An app copies one and changes what it wants, or makes one
//! from a few numbers, and can switch between them at any time:
//!
//!     const mine = style: {
//!         var s = Style.make(.{ .corner = 0, .height = 28 });
//!         s.look(.button).padding = .{ .axis = .{ 0, 20 } };
//!         break :style s;
//!     };
//!     ...
//!     ui.style = &mine;
//!
//! A control sets what it is and does: its role, states and children. What is
//! here is only for the eye, so no style can break a control for the keyboard
//! or for screen readers. Colors come from slots, see controls.zig.
const std = @import("std");
const types = @import("../core/types.zig");
const controls = @import("controls.zig");
const ui_mod = @import("ui.zig");
const Token = @import("../core/slots.zig").TokenSlot;
const Look = types.Look;
const Ui = ui_mod.Ui;
const Node = ui_mod.Node;

pub const Part = enum {
    // Text
    text,
    heading,
    /// Beside a control in a form.
    label,
    label_disabled,
    /// Below one, to explain it or say what is wrong.
    hint,
    problem,

    // Buttons, of three kinds. With only an icon they are as wide as high.
    button,
    button_label,
    button_icon,
    primary,
    primary_label,
    primary_icon,
    flat,
    flat_label,
    flat_icon,

    // One to turn on, and one out of a few
    check,
    check_label,
    check_mark,
    check_mark_on,
    check_tick,
    /// Around all of them.
    radios,
    radio,
    radio_label,
    radio_mark,
    radio_dot,
    tabs,
    tab,
    tab_label,

    // Values
    field,
    /// A field with buttons.
    number,
    select,
    select_label,
    select_icon,
    slider,
    /// The part of the track before the handle, and after it. Both stretch.
    slider_done,
    slider_handle,
    slider_rest,
    splitter,
    /// Turned if the parts are above each other.
    splitter_grip,
    color,
    color_shown,
    swatch,

    // What opens over the page
    menu,
    /// Needs a `height`, and so does `menu_gap`: long menus scroll by them.
    menu_item,
    menu_label,
    menu_icon,
    menu_arrow,
    menu_keys,
    /// Between items, with the line in it.
    menu_gap,
    menu_line,
    dialog,
    /// Over the rest of the window.
    dialog_cover,
    panel,
    tooltip,
    notice,

    // Tables. Their widths and heights come from the table.
    table_header,
    table_title,
    table_heading,
    /// Between columns, where they are made wider.
    table_line,
    table_arrow,
    /// Opens the rows that belong to a row. The indent of one level is as wide.
    table_branch,
    table_row,
    table_cell,
    table_empty,
};

/// What most looks have in common.
pub const Basics = struct {
    /// Of controls that sit in one row.
    height: f32 = controls.HEIGHT,
    corner: f32 = 6,
    /// Of what opens over the page. Dialogs have half as much again.
    sheet_corner: f32 = 8,
    line: f32 = 1,
    /// Left and right in buttons and tabs.
    padding: f32 = 12,
    /// Between the parts of a control.
    gap: f32 = 6,
    shadow: @FieldType(Look, "shadow") = .{ .y = 6, .blur = 18, .color = .{ .literal = "#00000040" } },
    /// Of colors that change, and of what opens, in milliseconds.
    quick: f32 = 100,
    slow: f32 = 240,
};

pub const Style = struct {
    looks: std.EnumArray(Part, Look),
    /// Called for each part as it is made, for what no look can say, such as
    /// an outline of its own. `Ui.size` has its size from the build before.
    finish: ?*const fn (ui: *Ui, node: *Node, part: Part) void = null,

    pub fn look(s: *Style, part: Part) *Look {
        return s.looks.getPtr(part);
    }

    pub fn get(s: *const Style, part: Part) *const Look {
        return s.looks.getPtrConst(part);
    }

    /// The standard style, with other measures.
    pub fn make(b: Basics) Style {
        const line: types.Spacing = .{ .uniform = b.line };
        const quick: types.Transition = .{ .duration = b.quick };
        const slow: types.Transition = .{ .duration = b.slow, .easing = .spring };
        const away: types.Pose = .{ .opacity = 0, .scale = 0.8 };
        const pressable: Look = .{ .direction = .row, .@"align" = .center, .min_height = b.height, .border_radius = b.corner, .transition = quick };

        var button = pressable;
        button.justify = .center;
        button.gap = b.gap;
        button.padding = .{ .axis = .{ 0, b.padding } };
        button.background = tint(.button);
        button.border = .{ .width = line, .color = tint(.button_border) };
        var primary = button;
        primary.background = tint(.primary);
        primary.border = .{ .width = line, .color = tint(.primary) };
        var flat = button;
        flat.background = tint(.item);
        flat.border = null;
        var check = pressable;
        check.gap = 8;
        check.padding = .{ .axis = .{ 0, 4 } };
        check.background = tint(.item);
        var mark = square(18);
        mark.border_radius = @min(4, b.corner);
        mark.background = tint(.field);
        mark.border = .{ .width = line, .color = tint(.button_border) };
        var mark_on = mark;
        mark_on.background = tint(.primary);
        mark_on.border = .{ .width = line, .color = tint(.primary) };
        var ring = mark;
        ring.border_radius = 9;
        ring.@"align" = .center;
        ring.justify = .center;
        ring.direction = .row;
        var dot = square(10);
        dot.border_radius = 5;
        dot.background = tint(.primary);
        var tab = pressable;
        tab.padding = .{ .axis = .{ 0, b.padding } };
        tab.background = tint(.item);

        const field: Look = .{ .min_height = b.height, .padding = .{ .axis = .{ 4, 8 } }, .background = tint(.field), .border = .{ .width = line, .color = tint(.field_border) }, .border_radius = b.corner, .color = tint(.field_text) };
        var select = field;
        select.direction = .row;
        select.@"align" = .center;
        select.gap = b.gap;
        var handle = square(18);
        handle.border_radius = 9;
        handle.background = .token(Token.surface_raised);
        handle.border = .{ .width = .{ .uniform = 3 }, .color = tint(.primary) };
        var swatch = square(32);
        swatch.border_radius = @min(5, b.corner);
        swatch.border = .{ .width = line, .color = .token(Token.border) };
        var color = button;
        color.min_width = 56;
        color.padding = .{ .axis = .{ 5, 6 } };

        // A raised panel. It grows from its source and shrinks back.
        const sheet: Look = .{ .direction = .column, .background = .token(Token.surface_raised), .border = .{ .width = line, .color = .token(Token.border) }, .border_radius = b.sheet_corner, .shadow = b.shadow, .transition = slow, .enter = away, .exit = away };
        var menu = sheet;
        menu.padding = .{ .uniform = 4 };
        var item = pressable;
        item.min_height = null;
        item.height = .{ .number = b.height };
        item.gap = 8;
        item.padding = .{ .axis = .{ 0, 10 } };
        item.background = tint(.item);
        var dialog = sheet;
        dialog.padding = .{ .uniform = 20 };
        dialog.gap = 14;
        dialog.border_radius = b.sheet_corner * 1.5;
        var panel = sheet;
        panel.width = .{ .number = 240 };
        panel.padding = .{ .uniform = 12 };
        panel.gap = 8;
        var tooltip = sheet;
        tooltip.padding = .{ .axis = .{ 5, 9 } };
        tooltip.max_width = 280;

        return .{ .looks = .init(.{
            .text = .{ .color = .token(Token.text_primary) },
            .heading = .{ .color = .token(Token.text_primary), .weight = .bold },
            .label = .{ .color = .token(Token.text_primary) },
            .label_disabled = .{ .color = .token(Token.text_secondary) },
            .hint = .{ .size = 13, .color = .token(Token.text_secondary) },
            .problem = .{ .size = 13, .color = .token(Token.error_token) },
            .button = button,
            .button_label = caption(.button_text),
            .button_icon = icon(18, .button_text),
            .primary = primary,
            .primary_label = caption(.primary_text),
            .primary_icon = icon(18, .primary_text),
            .flat = flat,
            .flat_label = caption(.item_text),
            .flat_icon = icon(18, .item_text),
            .check = check,
            .check_label = caption(.button_text),
            .check_mark = mark,
            .check_mark_on = mark_on,
            .check_tick = icon(16, .primary_text),
            .radios = .{ .direction = .row, .wrap = true, .gap = 8 },
            .radio = check,
            .radio_label = caption(.button_text),
            .radio_mark = ring,
            .radio_dot = dot,
            .tabs = .{ .direction = .row, .gap = 4 },
            .tab = tab,
            .tab_label = caption(.item_text),
            .field = field,
            .number = .{ .direction = .row, .@"align" = .center, .gap = 4 },
            .select = select,
            .select_label = .{ .flex = 1, .text_overflow = .ellipsis, .color = tint(.field_text) },
            .select_icon = icon(16, .field_text),
            .slider = .{ .direction = .row, .@"align" = .center, .min_height = b.height, .min_width = 60, .border_radius = @min(5, b.corner) },
            .slider_done = .{ .height = .{ .number = 4 }, .background = tint(.primary), .border_radius = 2 },
            .slider_handle = handle,
            .slider_rest = .{ .height = .{ .number = 4 }, .background = .token(Token.border), .border_radius = 2 },
            .splitter = .{ .direction = .row, .@"align" = .center, .justify = .center, .width = .{ .number = 12 }, .background = tint(.button), .border = .{ .width = line, .color = tint(.field_border) } },
            .splitter_grip = .{ .width = .{ .number = 3 }, .height = .{ .number = 32 }, .background = .token(Token.text_secondary), .border_radius = 2 },
            .color = color,
            .color_shown = .{ .flex = 1, .height = .{ .number = 18 }, .border_radius = @min(3, b.corner) },
            .swatch = swatch,
            .menu = menu,
            .menu_item = item,
            .menu_label = caption(.item_text),
            .menu_icon = icon(16, .item_text),
            .menu_arrow = icon(14, .item_text),
            .menu_keys = .{ .color = tint(.item_text), .size = 12 },
            .menu_gap = .{ .height = .{ .number = 9 }, .padding = .{ .uniform = 4 } },
            .menu_line = .{ .height = .{ .number = 1 }, .background = .token(Token.border) },
            .dialog = dialog,
            .dialog_cover = .{ .background = .{ .literal = "#00000066" }, .enter = .{ .opacity = 0 }, .exit = .{ .opacity = 0 }, .transition = slow },
            .panel = panel,
            .tooltip = tooltip,
            .notice = .{ .padding = .{ .axis = .{ 8, 10 } }, .border_radius = b.corner, .border = .{ .width = line, .color = .token(Token.error_token) } },
            .table_header = .{ .border = .{ .width = .{ .sides = .{ 0, 0, 1, 0 } }, .color = .token(Token.border) }, .background = .token(Token.surface_raised) },
            .table_title = .{ .direction = .row, .@"align" = .center, .background = tint(.item) },
            .table_heading = .{ .weight = .semibold, .color = .token(Token.text_secondary), .text_overflow = .ellipsis, .flex = 1 },
            .table_line = .{ .width = .{ .number = 1 }, .height = .{ .number = 16 }, .background = .token(Token.border) },
            .table_arrow = .{ .width = .{ .number = 8 }, .height = .{ .number = 5 }, .background = .token(Token.text_secondary) },
            .table_branch = icon(20, .item_text),
            .table_row = .{ .direction = .row, .@"align" = .center, .background = tint(.item), .cursor = .default },
            .table_cell = .{ .direction = .row, .@"align" = .center, .color = tint(.item_text), .text_overflow = .ellipsis },
            .table_empty = .{ .color = .token(Token.text_secondary), .padding = .{ .uniform = 16 } },
        }) };
    }
};

pub const standard: Style = .make(.{});

/// A color that depends on the control's state.
pub fn tint(comptime color: controls.Style) types.ColorRef {
    return comptime (controls.Controls{ .arena = undefined }).color(color);
}

fn square(size: f32) Look {
    return .{ .width = .{ .number = size }, .height = .{ .number = size } };
}

fn caption(comptime color: controls.Style) Look {
    return .{ .text_overflow = .ellipsis, .color = tint(color) };
}

fn icon(size: f32, comptime color: controls.Style) Look {
    var it = square(size);
    it.color = tint(color);
    return it;
}

test "a style is made from a few numbers, and changed part by part" {
    var s = Style.make(.{ .corner = 0, .height = 28 });
    try std.testing.expectEqual(0, s.get(.field).border_radius.?);
    try std.testing.expectEqual(28, s.get(.menu_item).height.?.number);
    s.look(.button).gap = 1;
    try std.testing.expectEqual(1, s.get(.button).gap.?);
    try std.testing.expectEqual(6, standard.get(.primary).gap.?);
}
