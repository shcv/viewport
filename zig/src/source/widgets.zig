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
const pressable: Props = .{ .direction = .row, .@"align" = .center, .interactive = .clickable, .min_height = looks.HEIGHT, .border_radius = 6, .transition = .{ .duration = 100 } };
pub const button_look = look: {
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
const flat_look = look: {
    var p = button_look;
    p.background = tint(.item);
    p.border = null;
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

/// A raised panel over the page. It grows from its source and shrinks back.
pub const sheet_look: Props = .{
    .direction = .column,
    .background = .token(Token.surface_raised),
    .border = .{ .width = .{ .uniform = 1 }, .color = .token(Token.border) },
    .border_radius = 8,
    .shadow = .{ .y = 6, .blur = 18, .color = .{ .literal = "#00000040" } },
    .transition = .{ .duration = 240, .easing = .spring },
    .enter = .{ .opacity = 0, .scale = 0.8 },
    .exit = .{ .opacity = 0, .scale = 0.8 },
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

pub fn icon(ui: *Ui, kind: types.Icon, comptime size: f32, comptime color: types.ColorRef, on: []const []const u8) void {
    const p = &ui.add(null, .image, .{ .width = .{ .number = size }, .height = .{ .number = size }, .color = color }).props;
    p.picture = .{ .icon = kind };
    p.states = on;
}

pub const PictureOptions = struct {
    /// The number given to `Ui.picture`.
    slot: u32,
    /// What it shows. Without one it is decoration, and screen readers skip it.
    name: ?[]const u8 = null,
};

/// Without a size it has a unit for each pixel, if there is room. If one side
/// is set, the other keeps the proportions.
pub fn picture(ui: *Ui, key: anytype, comptime look: types.NodeProps, o: PictureOptions) *Node {
    const node = ui.add(key, .image, look);
    node.props.picture = .{ .slot = o.slot };
    node.props.name = o.name;
    return node;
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
    /// An icon of your own, as the `d` of a path in SVG. It is drawn with a
    /// line in a square of 24 units, like the others.
    drawing: ?[]const u8 = null,
    /// The label is then only for screen readers and agents.
    icon_only: bool = false,
    primary: bool = false,
    selected: bool = false,
    /// It stays on until pressed again. Screen readers then say which it is.
    toggle: bool = false,
    /// Without a border, for toolbars. When selected it stands out more.
    flat: bool = false,
    disabled: bool = false,
    /// The name of the command, for keymaps and agents.
    action: ?[]const u8 = null,
    description: ?[]const u8 = null,
    /// Keys that do the same, as in `Ui.command`. They work for as long as the
    /// button is built, and a keymap can give it others. Only `button` looks
    /// at them.
    shortcut: ?[]const u8 = null,
};

/// Returns whether it was clicked.
pub fn button(ui: *Ui, key: anytype, o: Button) bool {
    const node = buttonNode(ui, key, o);
    if (o.shortcut == null and o.action == null) return ui.clicked(node);
    if (node.props.description == null) if (ui.keysFor(o.action, o.shortcut)) |keys| {
        node.props.description = keysLabel(ui, keys);
    };
    // Nothing else gets the keys of a disabled one, such as a browser's own Save.
    return ui.clicked(node) or (ui.command(o.action, o.shortcut) and !o.disabled);
}

/// "mod+shift+z" as "Ctrl+Shift+Z", to show in menus and hints.
pub fn keysLabel(ui: *Ui, keys: []const u8) []const u8 {
    return @import("keys.zig").label(ui.arena, keys, ui.host.mainKey()) catch |err| {
        ui.fail(err);
        return keys;
    };
}

/// The button itself, for components which change more of it.
pub fn buttonNode(ui: *Ui, key: anytype, o: Button) *Node {
    defer ui.end();
    return openButton(ui, key, o);
}

fn openButton(ui: *Ui, key: anytype, o: Button) *Node {
    return if (o.primary)
        buttonFrom(ui, key, o, primary_look, tint(.primary_text))
    else if (o.flat)
        buttonFrom(ui, key, o, flat_look, tint(.item_text))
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
    const bare = (o.icon != null or o.drawing != null) and o.icon_only;
    const node = if (bare) ui.begin(key, .box, square) else ui.begin(key, .box, look);
    const on = states(.{ .selected = o.selected, .disabled = o.disabled });
    node.props.name = o.label;
    node.props.states = on;
    node.props.action = o.action;
    node.props.description = o.description;
    if (o.toggle) node.props.flags = .{ .toggle = true };
    if (o.icon) |kind| icon(ui, kind, 18, color, on);
    if (o.drawing) |d| {
        const drawn = ui.add(null, .box, .{ .width = .{ .number = 18 }, .height = .{ .number = 18 }, .border = .{ .width = .{ .uniform = 1.65 }, .color = color } });
        drawn.props.states = on;
        var path = ui.outline();
        path.svg(d);
        ui.shape(drawn, &path, .{ 24, 24 });
    }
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
    /// How to show and read it, if not as a plain number.
    format: ?Format = null,
    placeholder: []const u8 = "",
    disabled: bool = false,
    /// Buttons to change it.
    steps: bool = true,

    pub const Reading = union(enum) { value: f64, problem: []const u8 };

    /// What typed text means.
    pub fn read(n: Number, arena: std.mem.Allocator, s: []const u8) Reading {
        const v = (if (n.format) |f| f.read(f.context, s) else Format.parse(s)) orelse return .{ .problem = if (n.format) |f| f.problem else "This is not a number" };
        if (v >= n.min and v <= n.max) return .{ .value = v };
        var low: [64]u8 = undefined;
        var high: [64]u8 = undefined;
        const least = n.write(&low, n.min);
        const most = n.write(&high, n.max);
        return .{ .problem = (if (std.math.isInf(n.max)) std.fmt.allocPrint(arena, "At least {s}", .{least}) else if (std.math.isInf(n.min)) std.fmt.allocPrint(arena, "At most {s}", .{most}) else std.fmt.allocPrint(arena, "Between {s} and {s}", .{ least, most })) catch "Out of range" };
    }

    pub fn write(n: Number, buffer: []u8, v: f64) []const u8 {
        return if (n.format) |f| f.write(f.context, buffer, v) else Format.plain(buffer, v, n.decimals);
    }
};

/// How a number is shown, and read from what the user types. An app can bring
/// its own, for lengths, angles, dates or anything else that is one number.
pub const Format = struct {
    context: ?*const anyopaque = null,
    /// Write it into the buffer and return that part of it.
    write: *const fn (context: ?*const anyopaque, buffer: []u8, value: f64) []const u8,
    /// Null if it is not one, or not yet.
    read: *const fn (context: ?*const anyopaque, text: []const u8) ?f64,
    /// What to say then.
    problem: []const u8 = "This is not a number",
    input_mode: types.InputMode = .decimal,

    /// With a unit behind it, which may be left out: `45°`, `12 mm`.
    pub fn unit(comptime name: []const u8, comptime decimals: u8) Format {
        const Unit = struct {
            fn write(_: ?*const anyopaque, buffer: []u8, value: f64) []const u8 {
                return withUnit(buffer, value, name, decimals);
            }
            fn read(_: ?*const anyopaque, s: []const u8) ?f64 {
                return readUnit(s, name);
            }
        };
        return .{ .write = Unit.write, .read = Unit.read };
    }

    pub fn withUnit(buffer: []u8, value: f64, name: []const u8, decimals: u8) []const u8 {
        var digits: [64]u8 = undefined;
        return std.fmt.bufPrint(buffer, "{s}{s}", .{ plain(&digits, value, decimals), name }) catch "";
    }

    pub fn readUnit(s: []const u8, name: []const u8) ?f64 {
        const all = std.mem.trim(u8, s, " ");
        const bare = std.mem.trim(u8, name, " ");
        return parse(if (std.ascii.endsWithIgnoreCase(all, bare)) all[0 .. all.len - bare.len] else all);
    }

    /// Inches, shown as `8' 6 1/2"` to the nearest sixteenth. Also reads
    /// `8'6.5`, `8 ft 6 in`, `6-1/2` and `102.5`.
    pub const feet_inches: Format = .{ .write = writeFeet, .read = readFeet, .problem = "Type a length, such as 8' 6 1/2\"", .input_mode = .text };

    fn plain(buffer: []u8, value: f64, decimals: u8) []const u8 {
        const s = std.fmt.bufPrint(buffer, "{d:.[1]}", .{ value, decimals }) catch return "";
        // Not "-0.00".
        return if (s[0] == '-' and std.mem.indexOfAny(u8, s, "123456789") == null) s[1..] else s;
    }

    fn parse(s: []const u8) ?f64 {
        const v = std.fmt.parseFloat(f64, std.mem.trim(u8, s, " ")) catch return null;
        return if (std.math.isFinite(v)) v else null;
    }

    fn writeFeet(_: ?*const anyopaque, buffer: []u8, value: f64) []const u8 {
        if (!(@abs(value) < 1e12)) return "";
        const all: u64 = @intFromFloat(@round(@abs(value) * 16));
        const feet = all / 192;
        const inches = all % 192 / 16;
        var part = all % 16;
        var of: u64 = 16;
        while (part > 0 and part % 2 == 0) : (part /= 2) of /= 2;
        var out: std.Io.Writer = .fixed(buffer);
        const done = done: {
            if (value < 0 and all > 0) out.writeByte('-') catch break :done false;
            if (feet > 0) out.print("{d}'", .{feet}) catch break :done false;
            if (feet > 0 and all % 192 > 0) out.writeByte(' ') catch break :done false;
            if (inches > 0 or (feet == 0 and part == 0)) out.print("{d}", .{inches}) catch break :done false;
            if (inches > 0 and part > 0) out.writeByte(' ') catch break :done false;
            if (part > 0) out.print("{d}/{d}", .{ part, of }) catch break :done false;
            if (feet == 0 or all % 192 > 0) out.writeByte('"') catch break :done false;
            break :done true;
        };
        return if (done) out.buffered() else "";
    }

    fn readFeet(_: ?*const anyopaque, typed: []const u8) ?f64 {
        var rest = std.mem.trim(u8, typed, " ");
        const negative = std.mem.startsWith(u8, rest, "-");
        if (negative) rest = rest[1..];
        var total: f64 = 0;
        var any = false;
        for ([_][]const u8{ "'", "′", "’", "ft" }) |mark| if (std.mem.indexOf(u8, rest, mark)) |i| {
            total = 12 * (amount(rest[0..i]) orelse return null);
            rest = std.mem.trim(u8, rest[i + mark.len ..], " ");
            any = true;
            break;
        };
        for ([_][]const u8{ "\"", "″", "”", "in" }) |mark| if (std.mem.endsWith(u8, rest, mark)) {
            rest = rest[0 .. rest.len - mark.len];
            if (rest.len == 0) return null;
            break;
        };
        if (rest.len > 0 or !any) total += amount(rest) orelse return null;
        return if (negative) -total else total;
    }

    /// `6`, `6.5`, `1/2`, `6 1/2` or `6-1/2`, and not negative.
    fn amount(s: []const u8) ?f64 {
        const all = std.mem.trim(u8, s, " ");
        const slash = std.mem.indexOfScalar(u8, all, '/') orelse return positive(all);
        const under = positive(all[slash + 1 ..]) orelse return null;
        const top = std.mem.trimEnd(u8, all[0..slash], " ");
        const at = std.mem.lastIndexOfAny(u8, top, " -");
        const whole = if (at) |i| positive(top[0..i]) orelse return null else 0;
        const over = positive(if (at) |i| top[i + 1 ..] else top) orelse return null;
        return if (under > 0) whole + over / under else null;
    }

    fn positive(s: []const u8) ?f64 {
        const v = parse(s) orelse return null;
        return if (v >= 0 and !std.mem.startsWith(u8, std.mem.trim(u8, s, " "), "-")) v else null;
    }
};

/// A number that is typed, with buttons to change it. App data keeps the last
/// good value while the text is not a valid number. Returns the new value.
pub fn number(ui: *Ui, key: anytype, o: Number) ?f64 {
    const Draft = struct {
        text: [64]u8 = undefined,
        len: usize = 0,
        on: bool = false,
        /// What app data should have. If not, something else changed it, such
        /// as undo, and that counts more.
        last: f64 = 0,
    };
    const box = ui.begin(key, .box, .{ .direction = .row, .@"align" = .center, .gap = 4, .role = .group });
    defer ui.end();
    box.props.name = o.name;
    const draft = ui.state("draft", Draft, .{});
    if (draft.last != o.value or o.disabled) draft.on = false;
    const reading = if (draft.on) o.read(ui.arena, draft.text[0..draft.len]) else null;
    const bad = reading != null and reading.? == .problem;
    var buffer: [64]u8 = undefined;
    const shown = if (draft.on) draft.text[0..draft.len] else o.write(&buffer, o.value);
    const input = fieldNode(ui, "value", .{ .name = o.name, .value = ui.arena.dupe(u8, shown) catch "", .placeholder = o.placeholder, .input_mode = if (o.format) |f| f.input_mode else .decimal, .disabled = o.disabled });
    ui.look(input).flex = 1;
    // In a form, problems can wait until the user goes on, and then stay to be
    // solved. Elsewhere nobody would ask, so the last good value returns.
    const form = ui.keeper != null;
    if (bad and (!form or ui.strict or !ui.focused(input))) input.props.states = states(.{ .invalid = true });
    if (bad) ui.flaw(input, reading.?.problem);
    if (draft.on and !(bad and form) and !ui.focused(input)) {
        draft.on = false;
        ui.refresh();
    }
    if (ui.edited(input)) |now| {
        if (now.len > draft.text.len) return null;
        @memcpy(draft.text[0..now.len], now);
        draft.len = now.len;
        draft.on = true;
        draft.last = o.value;
        switch (o.read(ui.arena, now)) {
            .problem => return null,
            .value => |v| {
                draft.last = v;
                return if (v != o.value) v else null;
            },
        }
    }
    var step: f64 = 0;
    if (o.steps) {
        if (button(ui, "less", .{ .label = "Less", .icon = .minus, .icon_only = true, .disabled = o.disabled or o.value <= o.min })) step = -o.step;
        if (button(ui, "more", .{ .label = "More", .icon = .plus, .icon_only = true, .disabled = o.disabled or o.value >= o.max })) step = o.step;
    }
    if (ui.pressed(box, "ArrowUp")) step = o.step;
    if (ui.pressed(box, "ArrowDown")) step = -o.step;
    if (step == 0 or o.disabled) return null;
    draft.on = false;
    const v = std.math.clamp(o.value + step, o.min, o.max);
    return if (v != o.value) v else null;
}

// ── Layers ─────────────────────────────────────────────────────────

pub const Item = struct {
    label: []const u8,
    icon: ?types.Icon = null,
    disabled: bool = false,
    action: ?[]const u8 = null,
    /// Keys that choose it, as in `Ui.command`, also while the menu is closed.
    shortcut: ?[]const u8 = null,
    /// A menu of its own, beside this one. The item itself is never chosen.
    items: []const Item = &.{},
    /// Draw a line above it, unless it is the first.
    apart: bool = false,
};

/// The item that `menu` or `contextMenu` returned the number of. They count
/// from the top, and what is in an item right after the item itself, so in a
/// menu without others in it these are the places in `items`.
pub fn itemAt(items: []const Item, number_of: usize) ?*const Item {
    var left = number_of;
    for (items) |*item| {
        if (left == 0) return item;
        left -= 1;
        const inside = countItems(item.items);
        if (left < inside) return itemAt(item.items, left);
        left -= inside;
    }
    return null;
}

fn countItems(items: []const Item) usize {
    var n = items.len;
    for (items) |item| n += countItems(item.items);
    return n;
}

const Choices = struct {
    open: bool = false,
    at: usize = 0,
    /// The focus was sent to the list.
    entered: bool = false,
    offset: f64 = 0,
    /// A point in the element to open from, instead of beside it.
    from: ?[2]f32 = null,
    /// The item whose own menu is open, and that menu's element.
    sub: ?usize = null,
    sub_list: u32 = 0,
    /// The pointer opened it, and the focus stays where it was.
    beside: bool = false,
    /// The focus is in it, or in a menu that opened from it.
    inside: bool = false,
    /// What the pointer rests on, and since when.
    rest: ?usize = null,
    since: f64 = 0,
    pointer: [2]f32 = .{ -1, -1 },
    /// The items whose menus took the place of this list, without room beside it.
    trail: [MOST_LEVELS]usize = undefined,
    depth: usize = 0,

    /// Show another level in the same place, with the focus on this item.
    fn show(self: *Choices, depth: usize, at: usize) void {
        self.depth = depth;
        self.at = at;
        self.offset = 0;
        self.entered = false;
        self.beside = false;
        self.rest = null;
    }

    fn toggle(self: *Choices, at: usize) void {
        self.* = .{ .open = !self.open, .at = at };
    }

    /// The next item that can be chosen, going round.
    fn step(self: *Choices, items: []const Item, from: usize, by: usize) void {
        for (0..items.len) |i| {
            const to = (from + i * by) % items.len;
            if (!items[to].disabled) {
                self.at = to;
                return;
            }
        }
    }
};

const CHOICE_HEIGHT = 32;
const LINE_HEIGHT = 9;
const SUB_WIDTH = 160;
const MOST_LEVELS = 8;
/// How long the pointer rests on an item before its menu opens, or another
/// one closes. It may cross other items on its way into an open menu.
const REST = 200;

/// Where an item is in its list. The number of items gives the whole height.
fn topOf(items: []const Item, at: usize) f64 {
    var y: f64 = 0;
    for (0..at) |i| y += CHOICE_HEIGHT + if (i > 0 and items[i].apart) @as(f64, LINE_HEIGHT) else 0;
    return y + if (at > 0 and at < items.len and items[at].apart) @as(f64, LINE_HEIGHT) else 0;
}

/// How many menus can open one from another.
fn levelsOf(items: []const Item) usize {
    var most: usize = 0;
    for (items) |item| if (!item.disabled) {
        most = @max(most, levelsOf(item.items));
    };
    return if (items.len == 0) 0 else most + 1;
}

/// A list that opens from the element around it. Returns the item chosen, as
/// `itemAt` counts them.
fn choices(ui: *Ui, comptime menu_role: bool, nested: bool, name: []const u8, all: []const Item, selected: ?usize, s: *Choices) ?usize {
    if (all.len == 0) s.open = false;
    if (!s.open) return null;
    const sheet = comptime sheet: {
        var p = sheet_look;
        p.role = if (menu_role) .menu else .listbox;
        p.padding = .{ .uniform = 4 };
        p.place = .{ .gap = 4 };
        break :sheet p;
    };
    const item_look = comptime look: {
        var p = pressable;
        p.role = if (menu_role) .menuitem else .option;
        p.height = .{ .number = CHOICE_HEIGHT };
        p.min_height = null;
        p.gap = 8;
        p.padding = .{ .axis = .{ 0, 10 } };
        p.background = tint(.item);
        break :look p;
    };
    // The list to show, and the number of its first item.
    var items = all;
    var first: usize = 0;
    var title: []const u8 = "";
    for (s.trail[0..s.depth], 0..) |at, level| {
        if (at >= items.len or items[at].disabled or items[at].items.len == 0) { // The app changed it.
            s.show(level, 0);
            break;
        }
        for (items[0..at]) |item| first += 1 + countItems(item.items);
        first += 1;
        title = items[at].label;
        items = items[at].items;
    }
    const back = s.depth > 0;
    if (back) {
        const with = ui.arena.alloc(Item, items.len + 1) catch |err| {
            ui.fail(err);
            return null;
        };
        with[0] = .{ .label = title, .icon = .arrow_left };
        @memcpy(with[1..], items);
        with[1].apart = true;
        items = with;
    }
    // Another level to show in place of this one.
    var go: ?struct { depth: usize, at: usize } = null;
    const opener = ui.parent().?.id;
    const node = ui.begin("choices", .scroll, sheet);
    defer ui.end();
    ui.extra(node).layer = ui.host.layers.floating;
    ui.extra(node).source = opener;
    if (nested) {
        ui.extra(node).place.?.side = .right;
        ui.look(node).min_width = SUB_WIDTH;
    } else if (s.from) |p| {
        ui.extra(node).place.?.x = p[0];
        ui.extra(node).place.?.y = p[1];
        ui.extra(node).place.?.gap = 0;
        ui.look(node).min_width = 160;
    } else ui.extra(node).rules = // At least as wide as what it opens from.
        ui.arena.dupe(types.SizeRule, &.{.{ .source = .{ .width_of = opener } }}) catch |err| none: {
            ui.fail(err);
            break :none null;
        };
    // Without room on one side for all menus that open from here, as on a
    // phone, each takes the place of the one before.
    const levels = levelsOf(items) -| 1;
    const stacked = back or (levels > 0 and stacked: {
        const r = ui.host.frame.?.bounds(node.id) orelse types.ComputedLayout{};
        break :stacked @max(r.x, ui.host.view.width - r.x - r.width) < @as(f32, @floatFromInt(levels * (SUB_WIDTH + 4) + 8));
    });
    if (stacked) s.sub = null;
    node.props.name = if (back) title else name;
    var chosen: ?usize = null;
    const height: f64 = @max(0, ui.size(node)[1] - 8);
    const limit = topOf(items, items.len) - height;
    // Keys pressed in a menu that opened from this one are not for this one.
    const mine = s.sub == null or std.mem.indexOfScalar(u32, ui.input.path, s.sub_list) == null;
    const pointed = !std.mem.eql(f32, &s.pointer, &ui.host.pointer);
    s.pointer = ui.host.pointer;

    const last = items.len - 1;
    s.at = @min(s.at, last);
    const before = s.at;
    if (!s.entered) s.step(items, s.at, 1);
    if (mine) {
        if (ui.pressed(node, "ArrowDown")) s.step(items, s.at + 1, 1);
        if (ui.pressed(node, "ArrowUp")) s.step(items, s.at + last, last);
        if (ui.pressed(node, "Home")) s.step(items, 0, 1);
        if (ui.pressed(node, "End")) s.step(items, last, last);
        if (ui.typed(node)) |letter| for (1..items.len + 1) |i| {
            const to = (s.at + i) % items.len;
            if (items[to].disabled or !std.ascii.startsWithIgnoreCase(items[to].label, letter)) continue;
            s.at = to;
            break;
        };
    }
    if (back and ui.pressed(node, "ArrowLeft")) go = .{ .depth = s.depth - 1, .at = s.trail[s.depth - 1] };
    if (nested and !back and mine and ui.pressed(node, "ArrowLeft")) {
        s.* = .{};
        ui.refresh();
        return null;
    }
    const moved = s.at != before or (!s.entered and !s.beside);
    var inside = false;
    if (moved and height > 0) {
        const top = topOf(items, s.at);
        s.offset = std.math.clamp(s.offset, @max(0, top + CHOICE_HEIGHT - height), top);
    }
    var number_of: usize = first;
    for (items, 0..) |item, i| {
        const returns = back and i == 0;
        if (i > 0 and item.apart) {
            _ = ui.begin(null, .box, .{ .height = .{ .number = LINE_HEIGHT }, .padding = .{ .uniform = 4 } });
            _ = ui.add(null, .box, .{ .height = .{ .number = 1 }, .background = .token(Token.border) });
            ui.end();
        }
        defer if (!returns) {
            number_of += 1 + countItems(item.items);
        };
        const more = item.items.len > 0 and !item.disabled;
        const option = ui.begin(i + s.depth * 65536, .box, item_look);
        defer ui.end();
        const on = states(.{ .selected = selected == i or s.sub == i, .disabled = item.disabled, .expanded = s.sub == i });
        option.props.name = item.label;
        if (returns) option.props.description = "Back";
        option.props.action = item.action;
        option.props.states = on;
        option.props.tab_index = if (i == s.at) 0 else -1;
        if (item.icon) |kind| icon(ui, kind, 16, tint(.item_text), on);
        caption(ui, item.label, tint(.item_text), on);
        if (item.items.len > 0) {
            ui.extra(option).collection = .{ .branch = true };
            _ = ui.add(null, .box, .{ .flex = 1, .min_width = 12 });
            icon(ui, .chevron_right, 14, tint(.item_text), on);
        } else if (ui.keysFor(item.action, item.shortcut)) |keys| {
            _ = ui.add(null, .box, .{ .flex = 1, .min_width = 12 });
            const hint = ui.add(null, .text, .{ .color = tint(.item_text), .size = 12 });
            hint.props.content = keysLabel(ui, keys);
            hint.props.states = on;
            option.props.description = hint.props.content;
        }
        if (moved and i == s.at) ui.focus(option);
        const inner = ui.state("sub", Choices, .{});
        if (ui.clicked(option) or (more and ui.focused(option) and ui.pressed(option, "ArrowRight"))) {
            if (returns) {
                go = .{ .depth = s.depth - 1, .at = s.trail[s.depth - 1] };
            } else if (more and stacked) {
                if (s.depth < MOST_LEVELS) {
                    s.trail[s.depth] = i - @intFromBool(back);
                    go = .{ .depth = s.depth + 1, .at = 1 };
                }
            } else if (more) {
                s.sub = i;
                s.at = i;
                inner.* = .{ .open = true };
                ui.refresh();
            } else chosen = number_of;
        }
        if (!stacked and ui.hovered(option)) {
            const now = ui.time() orelse REST;
            if (pointed and s.rest != i) {
                s.rest = i;
                s.since = if (ui.time() == null) 0 else now;
            }
            if (s.rest == i and s.sub != i and (more or s.sub != null)) {
                if (now - s.since < REST) ui.wake(REST - (now - s.since)) else {
                    s.sub = if (more) i else null;
                    inner.* = .{ .open = more, .beside = true };
                    ui.refresh();
                }
            }
        }
        if (s.sub == i) {
            if (choices(ui, menu_role, true, item.label, item.items, null, inner)) |k| chosen = number_of + 1 + k;
            inside = inside or inner.inside;
            s.sub_list = if (inner.open) ui.last().id else 0;
            if (!inner.open) {
                s.sub = null;
                if (!mine) ui.focus(option);
            }
        } else if (inner.open) inner.* = .{};
        inside = inside or ui.focused(option);
    }
    s.entered = height > 0 and !s.beside;
    s.inside = inside;
    _ = ui.scrolled(node, &s.offset, limit);
    s.offset = std.math.clamp(s.offset, 0, @max(0, limit));
    node.props.scroll_top = @floatCast(s.offset);
    // The Tab key went on to something else.
    const left = !moved and !inside and !nested and ui.host.focus_after == null and ui.host.viewer.core.focus_node != null and ui.host.viewer.core.modality == .keyboard;
    const away = std.mem.indexOfScalar(u32, ui.input.away, node.id) != null;
    const dismissed = ui.dismissed(node);
    if (back and dismissed and !away) go = .{ .depth = s.depth - 1, .at = s.trail[s.depth - 1] };
    if (go) |to| {
        // The first level has no way back above its items.
        s.show(to.depth, to.at + @intFromBool(to.depth > 0 and to.depth < s.depth));
        ui.refresh();
    } else if (chosen != null or dismissed or left) {
        s.* = .{};
        ui.refresh();
    }
    return chosen;
}

pub const Select = struct {
    name: []const u8,
    labels: []const []const u8,
    selected: ?usize,
    placeholder: []const u8 = "",
    disabled: bool = false,
};

/// One choice out of many. It shows the one chosen, and the others in a list
/// that opens. Returns the new choice.
pub fn select(ui: *Ui, key: anytype, o: Select) ?usize {
    const look = comptime look: {
        var p = field_look;
        p.role = .combobox;
        p.direction = .row;
        p.@"align" = .center;
        p.gap = 6;
        p.interactive = .clickable;
        break :look p;
    };
    const node = ui.begin(key, .box, look);
    defer ui.end();
    const s = ui.state("choices", Choices, .{});
    const at = if (o.selected) |i| (if (i < o.labels.len) i else null) else null;
    if (ui.clicked(node)) s.toggle(at orelse 0);
    if (!s.open and ui.focused(node)) {
        if (ui.pressed(node, "ArrowDown") or ui.pressed(node, "ArrowUp")) s.toggle(at orelse 0);
    }
    const on = states(.{ .expanded = s.open, .disabled = o.disabled });
    node.props.name = o.name;
    node.props.value = if (at) |i| o.labels[i] else "";
    node.props.states = on;
    const shown = ui.add(null, .text, .{ .flex = 1, .text_overflow = .ellipsis, .color = tint(.field_text) });
    shown.props.content = if (at) |i| o.labels[i] else o.placeholder;
    shown.props.states = on;
    icon(ui, .chevron_down, 16, tint(.field_text), on);
    if (!s.open) return null;
    const items = ui.arena.alloc(Item, o.labels.len) catch |err| {
        ui.fail(err);
        return null;
    };
    for (items, o.labels) |*item, label| item.* = .{ .label = label };
    const chosen = choices(ui, false, false, o.name, items, at, s) orelse return null;
    return if (chosen != at) chosen else null;
}

/// One choice out of a few, all in view. Returns the new choice. Arrow keys
/// move it, and Tab goes past the others.
pub fn radio(ui: *Ui, key: anytype, o: Select) ?usize {
    const look = comptime look: {
        var p = check_look;
        p.role = .radio;
        break :look p;
    };
    const ring = comptime ring: {
        var p = empty_mark_look;
        p.border_radius = 9;
        p.@"align" = .center;
        p.justify = .center;
        p.direction = .row;
        break :ring p;
    };
    const set = ui.begin(key, .box, .{ .direction = .row, .wrap = true, .gap = 8, .role = .group });
    defer ui.end();
    set.props.name = o.name;
    if (o.labels.len == 0) return null;
    const last = o.labels.len - 1;
    const at = @min(o.selected orelse 0, last);
    const moved: ?usize = if (ui.pressed(set, "ArrowRight") or ui.pressed(set, "ArrowDown")) (if (at == last) 0 else at + 1) else if (ui.pressed(set, "ArrowLeft") or ui.pressed(set, "ArrowUp")) (if (at == 0) last else at - 1) else null;
    var chosen = moved;
    for (o.labels, 0..) |label, i| {
        const node = ui.begin(i, .box, look);
        defer ui.end();
        const on = states(.{ .checked = o.selected == i, .disabled = o.disabled });
        node.props.name = label;
        node.props.states = on;
        node.props.tab_index = if (i == at) 0 else -1;
        ui.begin(null, .box, ring).props.states = on;
        if (o.selected == i) _ = ui.add(null, .box, .{ .width = .{ .number = 10 }, .height = .{ .number = 10 }, .border_radius = 5, .background = tint(.primary) });
        ui.end();
        caption(ui, label, tint(.button_text), on);
        if (moved == i) ui.focus(node);
        if (ui.clicked(node)) chosen = i;
    }
    return if (chosen != null and chosen != o.selected) chosen else null;
}

pub const Slider = struct {
    name: []const u8,
    value: f32,
    min: f32 = 0,
    max: f32 = 100,
    step: f32 = 1,
    /// The value in words, such as "40%", for screen readers.
    label: []const u8 = "",
    disabled: bool = false,
};

/// Returns the new value.
pub fn slider(ui: *Ui, key: anytype, o: Slider) ?f32 {
    const node = ui.begin(key, .box, .{ .direction = .row, .@"align" = .center, .min_height = looks.HEIGHT, .min_width = 60, .border_radius = 5, .role = .slider, .interactive = .focusable });
    defer ui.end();
    var range: types.ValueRange = .{ .value = o.value, .min = o.min, .max = o.max, .step = o.step };
    if (!range.valid()) {
        ui.fail(error.InvalidRange);
        return null;
    }
    range.value = range.snap(range.value);
    const at = (range.value - range.min) / (range.max - range.min);
    const on = states(.{ .disabled = o.disabled });
    ui.extra(node).range = range;
    node.props.name = o.name;
    node.props.value = if (o.label.len > 0) o.label else std.fmt.allocPrint(ui.arena, "{d}", .{range.value}) catch "";
    node.props.states = on;
    const done = ui.add(null, .box, .{ .height = .{ .number = 4 }, .background = tint(.primary), .border_radius = 2 });
    ui.look(done).flex = at;
    done.props.states = on;
    ui.add(null, .box, .{ .width = .{ .number = 18 }, .height = .{ .number = 18 }, .border_radius = 9, .background = .token(Token.surface_raised), .border = .{ .width = .{ .uniform = 3 }, .color = tint(.primary) } }).props.states = on;
    ui.look(ui.add(null, .box, .{ .height = .{ .number = 4 }, .background = .token(Token.border), .border_radius = 2 })).flex = 1 - at;
    return if (o.disabled) null else ui.adjusted(node);
}

pub const Splitter = struct {
    /// What it divides.
    name: []const u8,
    /// Of the space, for the part before it.
    percent: f32,
    min: f32 = 20,
    max: f32 = 80,
    /// The parts are above each other.
    stacked: bool = false,
};

/// A divider that can be dragged, between two parts of the row or column that
/// is open. Returns the new percentage. Use it, and what is left of 100, as
/// the `flex` of the parts. The arrow keys move it, and Enter centers it.
pub fn splitter(ui: *Ui, key: anytype, o: Splitter) ?f32 {
    const node = ui.begin(key, .box, .{ .direction = .row, .@"align" = .center, .justify = .center, .role = .separator, .interactive = .focusable, .background = tint(.button), .border = .{ .width = .{ .uniform = 1 }, .color = tint(.field_border) } });
    defer ui.end();
    const track = ui.levels[ui.depth - 2].node;
    var range: types.ValueRange = .{ .value = o.percent, .min = o.min, .max = o.max, .split = .{ .track = track.id, .stacked = o.stacked } };
    if (!range.valid() or range.min < 0 or range.max > 100) {
        ui.fail(error.InvalidRange);
        return null;
    }
    range.value = range.snap(range.value);
    ui.extra(node).range = range;
    node.props.name = o.name;
    node.props.value = std.fmt.allocPrint(ui.arena, "{d:.0}%", .{range.value}) catch "";
    const grip = ui.add(null, .box, .{ .background = .token(Token.text_secondary), .border_radius = 2 });
    const look = ui.look(node);
    if (o.stacked) look.height = .{ .number = 12 } else look.width = .{ .number = 12 };
    ui.look(grip).width = .{ .number = if (o.stacked) 32 else 3 };
    ui.look(grip).height = .{ .number = if (o.stacked) 3 else 32 };
    return ui.adjusted(node);
}

/// A part of the page that scrolls when it does not fit, and to what gets the
/// focus in it. Close it with `end`.
pub const Area = struct {
    ui: *Ui,
    node: *Node,
    content: *Node,
    offset: *f64,

    pub fn end(a: Area) void {
        const ui = a.ui;
        ui.end();
        const limit = @max(0, ui.size(a.content)[1] - ui.size(a.node)[1]);
        _ = ui.scrolled(a.node, a.offset, limit);
        a.offset.* = std.math.clamp(a.offset.*, 0, limit);
        a.node.props.scroll_top = @floatCast(a.offset.*);
        // Room for the scroll bar beside the controls.
        if (limit > 0) ui.look(a.content).padding = .{ .sides = .{ 0, 14, 0, 0 } };
        ui.end();
    }
};

pub fn area(ui: *Ui, key: anytype, comptime gap: f32) Area {
    const node = ui.begin(key, .scroll, .{ .direction = .column });
    const offset = ui.state("offset", f64, 0);
    ui.follow(node, offset);
    return .{ .ui = ui, .node = node, .content = ui.begin("content", .box, .{ .direction = .column, .gap = gap }), .offset = offset };
}

/// A button that opens a list of commands. Returns the one chosen.
pub fn menu(ui: *Ui, key: anytype, o: Button, items: []const Item) ?usize {
    const node = openButton(ui, key, o);
    defer ui.end();
    const s = ui.state("choices", Choices, .{});
    if (ui.clicked(node)) s.toggle(0);
    if (s.open) node.props.states = states(.{ .expanded = true, .selected = o.selected, .disabled = o.disabled });
    if (choices(ui, true, false, o.label, items, null, s)) |i| return i;
    return if (o.disabled) null else byKeys(ui, items);
}

fn byKeys(ui: *Ui, items: []const Item) ?usize {
    var chosen: ?usize = null;
    var at: usize = 0;
    for (items) |item| {
        if (item.items.len == 0) {
            if (ui.command(item.action, item.shortcut) and !item.disabled) chosen = at;
        } else if (!item.disabled) {
            if (byKeys(ui, item.items)) |i| chosen = at + 1 + i;
        }
        at += 1 + countItems(item.items);
    }
    return chosen;
}

/// A menu for what an element shows, which the user asks for with the right
/// button, a long press, or the menu key. Everything in it also needs another
/// way, since many people never look for this one. Call it while the element
/// is open, after its children. Returns the one chosen. The shortcuts work
/// while the focus is on the element or inside it.
///
///     const row = ui.begin(wall.id, .box, .{ ... });
///     defer ui.end();
///     ...
///     if (widgets.contextMenu(ui, row, "Wall", &.{ .{ .label = "Remove", .shortcut = "Delete" } })) |_| remove(wall);
pub fn contextMenu(ui: *Ui, node: *const Node, name: []const u8, items: []const Item) ?usize {
    ui.group("context menu");
    defer ui.endGroup();
    const s = ui.state("choices", Choices, .{});
    if (ui.menuAsked(node)) |at| s.* = .{ .open = true, .from = at };
    if (choices(ui, true, false, name, items, null, s)) |i| return i;
    return if (std.mem.indexOfScalar(u32, ui.input.path, node.id) != null) byKeys(ui, items) else null;
}

/// Open a window over the page, which takes no input until this closes. Put
/// anything in it, then close it with `ui.end()`:
///
///     const box = widgets.dialog(ui, "rename", "Rename wall", 360);
///     defer ui.end();
///     ...
///     if (ui.dismissed(box)) app.renaming = false;
pub fn dialog(ui: *Ui, key: anytype, title: []const u8, width: f32) *Node {
    // It covers the window, but the dialog takes the input.
    ui.group(key);
    const source = ui.state("source", struct { id: ?u32 }, .{ .id = ui.opener() }).id;
    const cover = ui.add("dialog cover", .box, .{
        .place = .{ .side = .over, .@"align" = .fill, .align_y = .fill, .anchor = types.Place.WINDOW },
        .flags = .{ .pass_through = true },
        .background = .{ .literal = "#00000066" },
        .enter = .{ .opacity = 0 },
        .exit = .{ .opacity = 0 },
        .transition = sheet_look.transition,
    });
    ui.endGroup();
    ui.extra(cover).layer = ui.host.layers.dialog;
    const node = ui.begin(key, .box, comptime look: {
        var p = sheet_look;
        p.role = .dialog;
        p.padding = .{ .uniform = 20 };
        p.gap = 14;
        p.border_radius = 12;
        p.place = .{ .side = .over, .@"align" = .center, .align_y = .center, .gap = 8, .anchor = types.Place.WINDOW };
        p.flags = .{ .modal = true };
        break :look p;
    });
    ui.extra(node).layer = ui.host.layers.dialog;
    ui.extra(node).source = source;
    node.props.name = title;
    // On a phone, as wide as the window.
    ui.look(node).width = .{ .number = @min(width, @max(0, ui.host.view.width - 16)) };
    _ = heading(ui, title);
    return node;
}

/// Say something beside a keyed element for as long as this is built, such as
/// what is wrong with it.
pub fn note(ui: *Ui, node: *const Node, content: []const u8) void {
    ui.group(node.id);
    defer ui.endGroup();
    const box = ui.begin("note", .box, comptime look: {
        var p = sheet_look;
        p.role = .status;
        p.padding = .{ .axis = .{ 5, 9 } };
        p.max_width = 280;
        p.place = .{ .side = .below, .gap = 4 };
        p.flags = .{ .pass_through = true };
        break :look p;
    });
    defer ui.end();
    box.props.name = content;
    ui.extra(box).place.?.anchor = node.id;
    ui.extra(box).layer = ui.host.layers.hint;
    ui.extra(box).source = node.id;
    _ = text(ui, content);
}

/// Explain an element while the pointer rests on it, or the keyboard is there.
/// Call it after the element is closed.
pub fn tooltip(ui: *Ui, node: *Node, content: []const u8) void {
    const Rest = struct { since: ?f64 = null };
    if (node.props.description == null) node.props.description = content;
    ui.group(node.id);
    defer ui.endGroup();
    const rest = ui.state("tooltip", Rest, .{});
    const core = &ui.host.viewer.core;
    const keyboard = ui.focused(node) and core.modality == .keyboard;
    if (!keyboard and (!ui.hovered(node) or core.pressed_node != null)) {
        rest.since = null;
        return;
    }
    if (ui.time()) |now| if (!keyboard) {
        const since = rest.since orelse now;
        rest.since = since;
        if (now - since < 500) return ui.wake(500 - (now - since));
    };
    const box = ui.begin("tip", .box, comptime look: {
        var p = sheet_look;
        p.role = .tooltip;
        p.padding = .{ .axis = .{ 5, 9 } };
        p.max_width = 280;
        p.place = .{ .side = .above, .@"align" = .center, .gap = 4 };
        p.flags = .{ .pass_through = true };
        break :look p;
    });
    defer ui.end();
    box.props.name = content;
    ui.extra(box).place.?.anchor = node.id;
    ui.extra(box).layer = ui.host.layers.hint;
    ui.extra(box).source = node.id;
    _ = text(ui, content);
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

    const State = struct { window: Window = .{}, focus: ?u32 = null, row: ?u32 = null };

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
        if (focus != s.focus or s.row != null) {
            const found: ?usize = if (focus) |id| for (self.node.children.items, self.first..) |child, i| {
                if (holds(child, id)) break i;
            } else null else null;
            if (found) |i| {
                if (focus != s.focus) w.reveal(@intCast(i));
            } else if (s.row != null and focus != null and focus == s.focus and !ui.index.contains(s.row.?)) {
                // Its row scrolled away. Stay in the list, for the keyboard.
                ui.focus(self.node);
            }
            s.row = if (found) |i| self.node.children.items[i - self.first].id else null;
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
    const part = s.window.visible(2, ui.ahead(node.id, .down));
    node.props.scroll_top = part.scroll_top;
    ui.extra(node).extent = .{ .height = s.window.pitch * @as(f32, @floatFromInt(o.count)), .y = @floatCast(s.window.y(part.first)) };
    const look = ui.arena.create(types.Look) catch |err| look: {
        ui.fail(err);
        break :look &ui.spare_look;
    };
    look.* = .{ .direction = .row, .@"align" = .center, .gap = 8, .height = .{ .number = s.window.pitch } };
    return .{ .ui = ui, .node = node, .first = part.first, .end = part.end, .state = s, .look = look };
}
