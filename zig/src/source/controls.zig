// controls.zig — App-side versions of the standard controls
// (specs/app-framework.md §4), built from basic elements.
//
// A control's look lives in slots that depend on its state, such as "darker
// while pressed". The app defines them once; the viewer then restyles on hover
// or press by itself. All colors derive from the theme, so dark mode and a
// user's own accent color work without the app.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const expr = @import("../core/expr.zig");
const Token = @import("../core/slots.zig").TokenSlot;
const VNode = types.VNode;
const CellValue = expr.CellValue;

/// Common height of controls that sit in one row.
pub const HEIGHT: f32 = 32;
const RADIUS: f32 = 6;

/// Slots, counted from `Controls.base`.
pub const Style = enum(u32) {
    button,
    button_border,
    button_text,
    primary,
    primary_text,
    item,
    item_text,
    field,
    field_border,
    field_text,
};

pub const Definition = struct { slot: u32, value: types.SlotValue };

pub const Controls = struct {
    /// Owns the elements and definitions. They are borrowed until it is freed.
    arena: Allocator,
    /// The first of the app's slots to use.
    base: u32 = 4096,

    /// The slots to define before showing any control.
    pub fn styles(self: Controls) Allocator.Error![]const Definition {
        const b: Build = .{ .a = self.arena };
        const raised = try b.token(.surface_raised);
        const text = try b.token(.text_primary);
        const accent = try b.token(.accent);
        const border = try b.token(.border);
        // Earlier states win.
        const list = [_]struct { Style, []const expr.CompoundEntry }{
            .{ .button, &.{
                .{ .state = "disabled", .value = try b.token(.surface) },
                .{ .state = "pressed", .value = try b.mix(raised, text, 0.16) },
                .{ .state = "hover", .value = try b.mix(raised, text, 0.07) },
                .{ .state = "default", .value = raised },
            } },
            .{ .button_border, &.{
                .{ .state = "disabled", .value = border },
                .{ .state = "hover", .value = try b.mix(border, text, 0.25) },
                .{ .state = "default", .value = border },
            } },
            .{ .button_text, &.{
                .{ .state = "disabled", .value = try b.faint() },
                .{ .state = "default", .value = text },
            } },
            .{ .primary, &.{
                .{ .state = "disabled", .value = try b.mix(border, try b.token(.surface), 0.4) },
                .{ .state = "pressed", .value = try b.mix(accent, text, 0.3) },
                .{ .state = "hover", .value = try b.mix(accent, text, 0.14) },
                .{ .state = "default", .value = accent },
            } },
            .{ .primary_text, &.{
                .{ .state = "disabled", .value = try b.faint() },
                .{ .state = "default", .value = try b.token(.text_on_accent) },
            } },
            .{ .item, &.{
                .{ .state = "disabled", .value = try b.alpha(text, 0) },
                .{ .state = "pressed", .value = try b.alpha(text, 0.14) },
                .{ .state = "selected", .value = try b.alpha(accent, 0.14) },
                .{ .state = "hover", .value = try b.alpha(text, 0.07) },
                .{ .state = "default", .value = try b.alpha(text, 0) },
            } },
            .{ .item_text, &.{
                .{ .state = "disabled", .value = try b.faint() },
                .{ .state = "selected", .value = accent },
                .{ .state = "default", .value = text },
            } },
            .{ .field, &.{
                .{ .state = "disabled", .value = try b.token(.surface) },
                .{ .state = "default", .value = raised },
            } },
            .{ .field_border, &.{
                .{ .state = "disabled", .value = border },
                .{ .state = "invalid", .value = try b.token(.error_token) },
                .{ .state = "focus", .value = accent },
                .{ .state = "hover", .value = try b.mix(border, text, 0.35) },
                .{ .state = "default", .value = border },
            } },
            .{ .field_text, &.{
                .{ .state = "disabled", .value = try b.faint() },
                .{ .state = "default", .value = text },
            } },
        };
        const out = try self.arena.alloc(Definition, list.len);
        for (out, list) |*d, item| d.* = .{
            .slot = self.base + @intFromEnum(item[0]),
            .value = .{ .cell = .{ .compound = .{ .entries = try self.arena.dupe(expr.CompoundEntry, item[1]) } } },
        };
        return out;
    }

    pub fn color(self: Controls, style: Style) types.ColorRef {
        return .{ .slot = self.base + @intFromEnum(style) };
    }

    pub const Button = struct {
        label: []const u8,
        /// An icon-only button keeps its accessible label.
        icon: ?types.Icon = null,
        icon_only: bool = false,
        primary: bool = false,
        action: ?[]const u8 = null,
        states: []const []const u8 = &.{},
    };

    /// Uses id and id + 1, plus id + 2 for a label beside an icon.
    pub fn button(self: Controls, id: u32, o: Button) Allocator.Error!VNode {
        const fill = self.color(if (o.primary) .primary else .button);
        const tint = self.color(if (o.primary) .primary_text else .button_text);
        const compact = o.icon != null and o.icon_only;
        var result = try self.pressable(id, o.label, o.states, tint, .{
            .role = .button,
            .action = o.action,
            .justify = .center,
            .width = if (compact) .{ .number = HEIGHT } else null,
            .min_height = HEIGHT,
            .gap = 6,
            .padding = .{ .axis = .{ 0, if (compact) 0 else 12 } },
            .background = fill,
            .border = .{ .width = .{ .uniform = 1 }, .color = if (o.primary) fill else self.color(.button_border) },
            .border_radius = RADIUS,
        });
        if (o.icon) |kind| {
            const pic = icon(id + 1, kind, 18, tint, o.states);
            if (compact) {
                result.children[0] = pic;
            } else {
                var label = result.children[0];
                label.id = id + 2;
                result.children = try self.arena.dupe(VNode, &.{ pic, label });
            }
        }
        return result;
    }

    pub fn icon(id: u32, kind: types.Icon, size: f32, tint: types.ColorRef, states: []const []const u8) VNode {
        return .{ .id = id, .node_type = .image, .props = .{
            .width = .{ .number = size },
            .height = .{ .number = size },
            .picture = .{ .icon = kind },
            .color = tint,
            .states = states,
        }, .children = &.{} };
    }

    pub const Item = struct {
        label: []const u8,
        states: []const []const u8 = &.{},
    };

    /// A row in a list to choose from. Uses the IDs `id` and `id + 1`.
    pub fn listItem(self: Controls, id: u32, o: Item) Allocator.Error!VNode {
        return self.pressable(id, o.label, o.states, self.color(.item_text), .{
            .role = .option,
            .min_height = 28,
            .padding = .{ .axis = .{ 0, 8 } },
            .background = self.color(.item),
            .border_radius = RADIUS,
        });
    }

    pub const Check = struct {
        label: []const u8,
        checked: bool,
        disabled: bool = false,
        action: ?[]const u8 = null,
    };

    /// Uses four IDs. A disabled checkbox still announces its value.
    pub fn checkbox(self: Controls, id: u32, o: Check) Allocator.Error!VNode {
        const states: []const []const u8 = if (o.checked)
            (if (o.disabled) &.{ "disabled", "checked" } else &.{"checked"})
        else if (o.disabled) &.{"disabled"} else &.{};
        const fill = self.color(if (o.checked) .primary else .field);
        const tick = icon(id + 3, .check, 16, self.color(.primary_text), states);
        const mark: VNode = .{
            .id = id + 2,
            .node_type = .box,
            .props = .{
                .width = .{ .number = 18 },
                .height = .{ .number = 18 },
                .border_radius = 4,
                .background = fill,
                .states = states,
                .border = .{ .width = .{ .uniform = 1 }, .color = if (o.checked) fill else self.color(.button_border) },
            },
            .children = if (o.checked) try self.arena.dupe(VNode, &.{tick}) else &.{},
        };
        var result = try self.pressable(id, o.label, states, self.color(.button_text), .{
            .role = .checkbox,
            .action = o.action,
            .min_height = HEIGHT,
            .gap = 8,
            .padding = .{ .axis = .{ 0, 4 } },
            .border_radius = RADIUS,
            .background = self.color(.item),
        });
        result.children = try self.arena.dupe(VNode, &.{ mark, result.children[0] });
        return result;
    }

    pub const Slider = struct {
        name: []const u8,
        range: types.ValueRange,
        /// Optional human-readable value including units.
        label: ?[]const u8 = null,
        disabled: bool = false,
        action: ?[]const u8 = null,
    };

    /// Horizontal slider. Reserve id through id+3. The outer 32-unit hit
    /// area stays usable even when the track is just four units tall.
    pub fn slider(self: Controls, id: u32, o: Slider) !VNode {
        if (!o.range.valid()) return error.InvalidRange;
        var r = o.range;
        r.value = r.snap(r.value);
        const ratio = (r.value - r.min) / (r.max - r.min);
        const tint: types.ColorRef = .token(if (o.disabled) Token.text_secondary else Token.accent);
        const kids = try self.arena.alloc(VNode, 3);
        for ([_]f32{ ratio, 1 - ratio }, [_]usize{ 0, 2 }) |part, i| {
            kids[i] = .{ .id = id + 1 + @as(u32, @intCast(i)), .node_type = .box, .children = &.{}, .props = .{
                .height = .{ .number = 4 },
                .flex = part,
                .background = if (i == 0) tint else .token(Token.border),
                .border_radius = 2,
            } };
        }
        kids[1] = .{ .id = id + 2, .node_type = .box, .children = &.{}, .props = .{
            .width = .{ .number = 18 },
            .height = .{ .number = 18 },
            .border_radius = 9,
            .background = .token(Token.surface_raised),
            .border = .{ .width = .{ .uniform = 3 }, .color = tint },
        } };
        return .{ .id = id, .node_type = .box, .children = kids, .props = .{
            .direction = .row,
            .@"align" = .center,
            .min_height = HEIGHT,
            .min_width = 60,
            .border_radius = 5,
            .range = r,
            .value = o.label,
            .name = o.name,
            .role = .slider,
            .interactive = .focusable,
            .states = if (o.disabled) &.{"disabled"} else &.{},
            .action = o.action,
        } };
    }

    pub const Split = struct {
        name: []const u8,
        /// Percentage of usable space assigned to the first pane.
        percent: f32 = 50,
        min: f32 = 20,
        max: f32 = 80,
        stacked: bool = false,
        size: f32 = 12,
    };

    /// Standalone divider for two flex children of the specified parent.
    /// Reserve id and id+1. An adjustment reports the new percentage.
    pub fn splitter(self: Controls, id: u32, track: u32, o: Split) !VNode {
        var r = types.ValueRange{ .value = o.percent, .min = o.min, .max = o.max, .split = .{ .track = track, .stacked = o.stacked } };
        if (track == 0 or !r.valid() or r.min < 0 or r.max > 100 or !(o.size >= 6 and o.size <= 100)) return error.InvalidRange;
        r.value = r.snap(r.value);
        const kids = try self.arena.alloc(VNode, 1);
        kids[0] = .{ .id = id + 1, .node_type = .box, .children = &.{}, .props = .{
            .width = .{ .number = if (o.stacked) 32 else 3 },
            .height = .{ .number = if (o.stacked) 3 else 32 },
            .background = .token(Token.text_secondary),
            .border_radius = 2,
        } };
        return .{ .id = id, .node_type = .box, .children = kids, .props = .{
            .range = r,
            .role = .separator,
            .interactive = .focusable,
            .name = o.name,
            .value = try std.fmt.allocPrint(self.arena, "{d:.0}%", .{r.value}),
            .width = if (!o.stacked) .{ .number = o.size } else null,
            .height = if (o.stacked) .{ .number = o.size } else null,
            .@"align" = .center,
            .justify = .center,
            .background = self.color(.button),
            .border = .{ .width = .{ .uniform = 1 }, .color = self.color(.field_border) },
        } };
    }

    /// Build an entire split pane. The parent, divider and grip reserve
    /// id through id+2. Keep stable IDs on the two panes themselves.
    pub fn split(self: Controls, id: u32, first: VNode, second: VNode, o: Split) !VNode {
        const children = try self.arena.alloc(VNode, 3);
        children[0] = first;
        children[1] = try self.splitter(id + 1, id, o);
        children[2] = second;
        const percent = children[1].props.range.?.value;
        for ([_]usize{ 0, 2 }, [_]f32{ percent, 100 - percent }) |i, value| {
            children[i].props.flex = value;
            if (o.stacked) children[i].props.height = if (value == 0) .{ .number = 0 } else null else children[i].props.width = if (value == 0) .{ .number = 0 } else null;
        }
        return .{ .id = id, .node_type = .box, .children = children, .props = .{ .direction = if (o.stacked) .column else .row, .flex = 1 } };
    }

    pub const Combo = struct {
        name: []const u8,
        value: []const u8,
        expanded: bool = false,
        disabled: bool = false,
        action: ?[]const u8 = null,
    };

    /// A select-only combobox trigger. The popup has a separate layout root.
    /// Uses three IDs.
    pub fn combo(self: Controls, id: u32, o: Combo) Allocator.Error!VNode {
        const states: []const []const u8 = if (o.disabled) &.{"disabled"} else if (o.expanded) &.{"expanded"} else &.{};
        const tint = self.color(.button_text);
        var result = try self.pressable(id, o.value, states, tint, .{
            .role = .combobox,
            .action = o.action,
            .value = o.value,
            .name = o.name,
            .min_height = HEIGHT,
            .gap = 6,
            .justify = .between,
            .border_radius = RADIUS,
            .padding = .{ .axis = .{ 0, 8 } },
            .background = self.color(.button),
            .border = .{ .width = .{ .uniform = 1 }, .color = self.color(.field_border) },
        });
        result.children = try self.arena.dupe(VNode, &.{ result.children[0], icon(id + 2, .chevron_down, 16, tint, states) });
        return result;
    }

    /// The label carries the app's states too, because each element only sees
    /// its own.
    fn pressable(self: Controls, id: u32, label: []const u8, states: []const []const u8, text: types.ColorRef, look: types.NodeProps) Allocator.Error!VNode {
        var props = look;
        props.direction = .row;
        props.@"align" = .center;
        props.interactive = .clickable;
        props.states = states;
        props.name = props.name orelse label;
        const children = try self.arena.alloc(VNode, 1);
        children[0] = .{ .id = id + 1, .node_type = .text, .props = .{ .content = label, .text_overflow = .ellipsis, .color = text, .states = states }, .children = &.{} };
        return .{ .id = id, .node_type = .box, .props = props, .children = children };
    }

    pub const Field = struct {
        input_mode: ?types.InputMode = null,
        name: ?[]const u8 = null,
        description: ?[]const u8 = null,
        value: []const u8 = "",
        placeholder: []const u8 = "",
        states: []const []const u8 = &.{},
    };

    /// A text field. The viewer handles typing.
    pub fn field(self: Controls, id: u32, o: Field) VNode {
        return .{ .id = id, .node_type = .input, .props = .{
            .role = .textbox,
            .input_mode = o.input_mode,
            .name = o.name,
            .description = o.description,
            .value = o.value,
            .placeholder = o.placeholder,
            .min_height = HEIGHT,
            .padding = .{ .axis = .{ 4, 8 } },
            .background = self.color(.field),
            .border = .{ .width = .{ .uniform = 1 }, .color = self.color(.field_border) },
            .border_radius = RADIUS,
            .color = self.color(.field_text),
            .states = o.states,
        }, .children = &.{} };
    }
};

const Build = struct {
    a: Allocator,

    fn op(self: Build, name: []const u8, args: []const CellValue) Allocator.Error!CellValue {
        return .{ .expr = .{ .op = name, .args = try self.a.dupe(CellValue, args) } };
    }
    fn token(self: Build, t: Token) Allocator.Error!CellValue {
        return self.op("ref", &.{.{ .number = @floatFromInt(@intFromEnum(t)) }});
    }
    fn mix(self: Build, x: CellValue, y: CellValue, t: f64) Allocator.Error!CellValue {
        return self.op("mix", &.{ x, y, .{ .number = t } });
    }
    fn alpha(self: Build, x: CellValue, t: f64) Allocator.Error!CellValue {
        return self.op("set-alpha", &.{ x, .{ .number = t } });
    }
    /// Text of a disabled control.
    fn faint(self: Build) Allocator.Error!CellValue {
        return self.mix(try self.token(.text_secondary), try self.token(.surface), 0.45);
    }
};

// ── Tests ──────────────────────────────────────────────────────────

const testing = std.testing;
const core_mod = @import("../viewer/viewer_core.zig");
const paint = @import("../viewer/paint.zig");

fn ignore(_: ?*anyopaque, _: core_mod.OutMessage) void {}

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    core: core_mod.ViewerCore,

    fn init(self: *Fixture, dark: bool) !Controls {
        self.arena = .init(testing.allocator);
        self.core = try .init(testing.allocator, ignore, null);
        var changed = try self.core.setTheme(dark);
        changed.deinit();
        const controls: Controls = .{ .arena = self.arena.allocator() };
        for (try controls.styles()) |d| try testing.expect(try self.core.handleDefine(d.slot, d.value));
        return controls;
    }
    fn deinit(self: *Fixture) void {
        self.core.deinit();
        self.arena.deinit();
    }
    fn get(self: *Fixture, ref: types.ColorRef, states: []const []const u8) !@import("../viewer/raster.zig").RGBA {
        var ctx: paint.Ctx = .{ .arena = self.arena.allocator(), .core = &self.core };
        return ctx.resolveColorRef(ref, states) orelse error.Unresolved;
    }
};

test "every style resolves in both themes, and states change it" {
    for ([_]bool{ false, true }) |dark| {
        var f: Fixture = undefined;
        const c = try f.init(dark);
        defer f.deinit();
        for (std.enums.values(Style)) |s| _ = try f.get(c.color(s), &.{});
        const plain = try f.get(c.color(.button), &.{});
        const hover = try f.get(c.color(.button), &.{"hover"});
        const pressed = try f.get(c.color(.button), &.{ "hover", "pressed" });
        try testing.expect(!std.meta.eql(plain, hover));
        try testing.expect(!std.meta.eql(hover, pressed));
        // A disabled control does not react.
        try testing.expectEqual(try f.get(c.color(.button), &.{"disabled"}), try f.get(c.color(.button), &.{ "disabled", "hover", "pressed" }));
    }
}

fn luminance(c: anytype) f64 {
    var out: f64 = 0;
    for ([_]f64{ @floatFromInt(c.r), @floatFromInt(c.g), @floatFromInt(c.b) }, [_]f64{ 0.2126, 0.7152, 0.0722 }) |v, w| {
        const s = v / 255;
        out += w * (if (s <= 0.04045) s / 12.92 else std.math.pow(f64, (s + 0.055) / 1.055, 2.4));
    }
    return out;
}

test "labels stay readable in every state" {
    const pairs = [_][2]Style{ .{ .button, .button_text }, .{ .primary, .primary_text }, .{ .field, .field_text } };
    for ([_]bool{ false, true }) |dark| {
        var f: Fixture = undefined;
        const c = try f.init(dark);
        defer f.deinit();
        for (pairs) |pair| for ([_][]const []const u8{ &.{}, &.{"hover"}, &.{"pressed"}, &.{"selected"}, &.{"invalid"} }) |states| {
            const a = luminance(try f.get(c.color(pair[0]), states));
            const b = luminance(try f.get(c.color(pair[1]), states));
            // The usual minimum for text (WCAG AA).
            try testing.expect((@max(a, b) + 0.05) / (@min(a, b) + 0.05) >= 4.5);
        };
    }
}

test "a button has room for its label and the common height" {
    var f: Fixture = undefined;
    const c = try f.init(false);
    defer f.deinit();
    const a = f.arena.allocator();
    const tree = @import("../core/tree.zig");
    const layout = @import("../viewer/layout.zig");
    var kids = [_]VNode{ try c.button(10, .{ .label = "Save" }), c.field(20, .{ .value = "24" }) };
    var t = tree.createRenderTree(a);
    try tree.setTreeRoot(&t, .{ .id = 1, .node_type = .box, .props = .{ .direction = .row, .@"align" = .center }, .children = &kids });
    var engine = layout.LayoutEngine.init(testing.allocator);
    defer engine.deinit();
    var result = try engine.layout(t.root.?, 400, 100);
    defer result.deinit(testing.allocator);
    const box = tree.findById(&t, 10).?.computed_layout.?;
    const label = tree.findById(&t, 11).?.computed_layout.?;
    try testing.expectEqual(HEIGHT, box.height);
    try testing.expectEqual(HEIGHT, tree.findById(&t, 20).?.computed_layout.?.height);
    try testing.expectEqual(label.width + 26, box.width);
    try testing.expectApproxEqAbs(box.y + box.height / 2, label.y + label.height / 2, 1);
    // The label belongs to the button when clicked.
    try testing.expectEqual(@as(u32, 10), layout.interactiveTargetAt(&result, label.x + 1, label.y + 1, .clickable).?.id);
}
