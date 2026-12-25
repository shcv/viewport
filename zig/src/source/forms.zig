//! Forms: labels, hints, problems and pages around any controls, built only
//! from the public parts of `Ui`.
//!
//! The app keeps the data, usually a copy that it applies when the form is
//! done. The form keeps what data cannot hold: text that is not a valid value
//! yet, and which problems to show. There is no list of fields. A control
//! reports a flaw while it is built, so what to check is said beside the field.
//!
//!     var form = forms.begin(ui, "hatch");
//!     form.tabs("Pages", &.{ "Pattern", "Position" });
//!     if (form.page(0)) {
//!         form.row("Spacing", .{ .hint = "Between lines" });
//!         if (w.number(ui, "spacing", .{ .value = draft.spacing, .min = 1 })) |v| draft.spacing = v;
//!         if (draft.spacing > draft.length) form.flaw("Larger than the wall");
//!         form.endRow();
//!         form.endPage();
//!     }
//!     ...
//!     switch (form.done(.{ .cancel = "Cancel" })) {
//!         .ok => apply(draft),
//!         .cancel => open = false,
//!         .none => {},
//!     }
const std = @import("std");
const types = @import("../core/types.zig");
const Token = @import("../core/slots.zig").TokenSlot;
const ui_mod = @import("ui.zig");
const w = @import("widgets.zig");
const Ui = ui_mod.Ui;
const Node = ui_mod.Node;

/// Narrower than this, labels are above their controls.
const NARROW = 380;
const GAP = 14;

pub const Row = struct {
    /// Always in view below the control.
    hint: []const u8 = "",
    /// Its controls do not count now. Give them `disabled` too.
    disabled: bool = false,
    /// If labels can repeat or change.
    key: ?[]const u8 = null,
};

pub const Buttons = struct {
    ok: []const u8 = "OK",
    /// Empty for none.
    cancel: []const u8 = "",
};

pub const Answer = enum(i32) { none, ok, cancel, other };

const State = struct {
    page: usize = 0,
    /// All pages are built now, to find every flaw.
    checking: bool = false,
    strict: bool = false,
    /// The height of the tallest page so far, at this width.
    height: f32 = 0,
    width: f32 = 0,
};

const Touched = struct { inside: bool = false, left: bool = false };

pub const Form = struct {
    ui: *Ui,
    node: *Node,
    state: *State,
    stacked: bool,
    keeper: ?u64,
    strict: bool,
    /// Of the first flaw.
    first: ?struct { page: usize, id: u32 } = null,
    start: usize,
    current: ?usize = null,
    area: w.Area = undefined,
    labels: std.ArrayList(*Node) = .empty,
    open: ?struct { o: Row, name: []const u8, node: *Node, label: *Node, body: *Node, controls: *Node, start: usize } = null,

    /// Show which pages there are, and let the user choose.
    pub fn tabs(f: *Form, name: []const u8, labels: []const []const u8) void {
        if (w.tabs(f.ui, "tabs", name, labels, f.state.page)) |i| f.state.page = i;
    }

    /// Whether to build this page now. If so, close it with `endPage`. It is
    /// also built while the form checks all pages, without being shown.
    pub fn page(f: *Form, i: usize) bool {
        if (i != f.state.page and !f.state.checking) return false;
        f.current = i;
        f.area = w.area(f.ui, i, 12);
        return true;
    }

    pub fn endPage(f: *Form) void {
        const i = f.current orelse return f.ui.fail(error.UnexpectedEnd);
        f.look();
        f.current = null;
        if (i == f.state.page) {
            f.area.end();
            // Dialogs do not jump when the page changes.
            const s = f.state;
            const now = f.ui.size(f.area.content)[1];
            if (s.height > now + GAP and now > 0) {
                const rest = f.ui.add(null, .scroll, .{});
                f.ui.look(rest).height = .{ .number = s.height - now - GAP };
            }
            s.height = @max(s.height, now);
            return;
        }
        f.ui.end();
        f.ui.discard();
        // They are not there to be measured.
        var n: usize = 0;
        for (f.labels.items) |label| if (f.ui.index.contains(label.id)) {
            f.labels.items[n] = label;
            n += 1;
        };
        f.labels.shrinkRetainingCapacity(n);
    }

    /// A label with the controls until `endRow`. Labels share one column, or
    /// are above the controls if there is little room. The first control gets
    /// the label as its name, and the focus when the label is clicked.
    pub fn row(f: *Form, name: []const u8, o: Row) void {
        const ui = f.ui;
        const key = o.key orelse name;
        const node = if (f.stacked) ui.begin(key, .box, .{ .direction = .column, .gap = 4 }) else ui.begin(key, .box, .{ .direction = .row, .@"align" = .start, .gap = 12 });
        const label = ui.begin("label", .box, .{ .direction = .row, .@"align" = .center, .interactive = .clickable, .tab_index = -1, .role = .group });
        const words = ui.add(null, .text, .{ .color = .token(Token.text_primary) });
        words.props.content = name;
        if (o.disabled) ui.look(words).color = .token(Token.text_secondary);
        ui.end();
        if (!f.stacked) {
            ui.look(label).min_height = 32;
            f.labels.append(ui.arena, label) catch |err| ui.fail(err);
        }
        const body = ui.begin("body", .box, .{ .direction = .column, .gap = 4 });
        if (!f.stacked) ui.look(body).flex = 1;
        f.open = .{ .o = o, .name = name, .node = node, .label = label, .body = body, .controls = ui.begin(null, .box, .{ .direction = .column, .gap = 4 }), .start = ui.flaws.items.len };
    }

    /// Something else is wrong with the controls of this row.
    pub fn flaw(f: *Form, message: []const u8) void {
        const r = f.open orelse return f.ui.fail(error.UnexpectedEnd);
        // The control is known when the row ends.
        f.ui.flaw(r.controls, message);
    }

    pub fn endRow(f: *Form) void {
        const ui = f.ui;
        const r = f.open orelse return ui.fail(error.UnexpectedEnd);
        f.open = null;
        ui.end();
        const control = first(r.controls);
        if (r.o.disabled) ui.flaws.shrinkRetainingCapacity(r.start);
        const flaws = ui.flaws.items[r.start..];
        // Going on to the buttons of a number is leaving its field.
        const inside = flaws.len > 0 and if (flaws[0].id == r.controls.id) ui.holdsFocus(r.controls) else ui.host.viewer.core.focus_node == flaws[0].id;
        for (flaws) |*x| if (x.id == r.controls.id) {
            x.id = (control orelse r.controls).id;
        };
        const touched = ui.state("touched", Touched, .{});
        // A problem shows once the user has left the field or wants to be done,
        // and goes away as soon as it is solved.
        if (flaws.len == 0) touched.* = .{} else if (inside) touched.inside = true else if (touched.inside) touched.* = .{ .left = true };
        const message = if (flaws.len > 0 and (ui.strict or touched.left)) flaws[0].message else "";
        if (r.o.hint.len > 0) note(ui, r.o.hint, Token.text_secondary);
        if (message.len > 0) note(ui, message, Token.error_token);
        if (control) |c| {
            if (c.props.name == null or c.props.name.?.len == 0) c.props.name = r.name;
            if (r.o.hint.len + message.len > 0) c.props.description = if (message.len == 0) r.o.hint else if (r.o.hint.len == 0) message else std.fmt.allocPrint(ui.arena, "{s}. {s}", .{ message, r.o.hint }) catch message;
            if (message.len > 0) c.props.states = with(ui, c.props.states, "invalid");
            if (ui.clicked(r.label) and !r.o.disabled) ui.focus(c);
        }
        ui.end();
        ui.end();
    }

    /// Something that is not about one field, such as why applying failed.
    pub fn notice(f: *Form, message: []const u8) void {
        if (message.len == 0) return;
        const node = f.ui.begin(null, .box, .{ .role = .status, .padding = .{ .axis = .{ 8, 10 } }, .border_radius = 6, .border = .{ .width = .{ .uniform = 1 }, .color = .token(Token.error_token) } });
        node.props.name = message;
        note(f.ui, message, Token.error_token);
        f.ui.end();
    }

    /// The buttons, and the end of the form. `ok` comes once nothing is wrong
    /// on any page. Otherwise the first problem gets the focus. Enter in a
    /// field does the same as the button.
    pub fn done(f: *Form, o: Buttons) Answer {
        const ui = f.ui;
        _ = ui.begin(null, .box, .{ .direction = .row, .justify = .end, .gap = 8 });
        const cancel = o.cancel.len > 0 and w.button(ui, "cancel", .{ .label = o.cancel });
        const ok = w.button(ui, "ok", .{ .label = o.ok, .primary = true });
        ui.end();
        if (f.finish(ok)) return .ok;
        return if (cancel) .cancel else .none;
    }

    /// The end of a form with other buttons, or none. `wanted` is whether the
    /// user wants to be done.
    pub fn finish(f: *Form, wanted: bool) bool {
        const ui = f.ui;
        f.look();
        if (f.labels.items.len > 0) f.share() catch |err| ui.fail(err);
        ui.end();
        ui.strict = f.strict;
        ui.keeper = f.keeper;
        const s = f.state;
        if (s.checking) {
            s.checking = false;
            s.strict = f.first != null;
            ui.refresh();
            const x = f.first orelse return true;
            s.page = x.page;
            ui.host.focus_after = x.id;
            return false;
        }
        const entered = if (ui.input.result.submitted) |id| interaction.inScope(f.node, id) and ui.input.result.submitted != null else false;
        if (wanted or entered) {
            s.checking = true;
            ui.refresh();
        }
        return false;
    }

    /// Note the first flaw since the last time.
    fn look(f: *Form) void {
        const flaws = f.ui.flaws.items;
        if (f.first == null and flaws.len > f.start) f.first = .{ .page = f.current orelse f.state.page, .id = flaws[f.start].id };
        f.start = flaws.len;
    }

    /// All labels as wide as the widest one.
    fn share(f: *Form) !void {
        const labels = f.labels.items;
        const widest = try f.ui.arena.alloc(types.SizeRule, labels.len);
        for (widest, labels) |*rule, label| rule.* = .{ .source = .{ .natural_of = label.id } };
        f.ui.extra(labels[0]).rules = widest;
        const same = try f.ui.arena.dupe(types.SizeRule, &.{.{ .bound = .equal, .source = .{ .width_of = labels[0].id } }});
        for (labels[1..]) |label| f.ui.extra(label).rules = same;
    }
};

const interaction = @import("../viewer/interaction.zig");

/// Close it with `done` or `finish`. It fills its parent, so give that a width.
pub fn begin(ui: *Ui, key: anytype) Form {
    const node = ui.begin(key, .box, .{ .direction = .column, .gap = GAP, .flex = 1 });
    const state = ui.state("form", State, .{});
    const width = ui.size(node)[0];
    if (state.width != width) state.* = .{ .page = state.page, .checking = state.checking, .strict = state.strict, .width = width };
    const f: Form = .{ .ui = ui, .node = node, .state = state, .stacked = width > 0 and width < NARROW, .keeper = ui.keep(), .strict = ui.strict, .start = ui.flaws.items.len };
    ui.strict = state.strict or state.checking;
    return f;
}

/// The first element that can have the focus.
fn first(node: *Node) ?*Node {
    if (node.node_type == .input or (node.props.interactive != null and (node.props.tab_index orelse 0) >= 0)) return node;
    for (node.children.items) |child| if (first(child)) |found| return found;
    return null;
}

fn note(ui: *Ui, content: []const u8, comptime tint: Token) void {
    ui.add(null, .text, .{ .size = 13, .color = .token(tint) }).props.content = content;
}

fn with(ui: *Ui, on: ?[]const []const u8, state: []const u8) []const []const u8 {
    const old = on orelse &.{};
    for (old) |s| if (std.mem.eql(u8, s, state)) return old;
    const out = ui.arena.alloc([]const u8, old.len + 1) catch |err| {
        ui.fail(err);
        return old;
    };
    @memcpy(out[0..old.len], old);
    out[old.len] = state;
    return out;
}

pub const Question = struct {
    title: []const u8,
    message: []const u8 = "",
    /// Say what happens, such as "Delete" or "Discard changes".
    ok: []const u8 = "OK",
    /// A third answer, such as "Discard" beside "Save". Empty for none.
    other: []const u8 = "",
    cancel: []const u8 = "Cancel",
};

/// A small dialog to be sure of something. Build it while the question is open
/// and stop when there is an answer. Cancel has the focus, so that Enter alone
/// loses nothing, and Escape means it too.
pub fn confirm(ui: *Ui, key: anytype, o: Question) Answer {
    const node = w.dialog(ui, key, o.title, 380);
    defer ui.end();
    if (o.message.len > 0) {
        _ = w.text(ui, o.message);
        node.props.description = o.message;
    }
    _ = ui.begin(null, .box, .{ .direction = .row, .justify = .end, .gap = 8 });
    defer ui.end();
    if (w.button(ui, "cancel", .{ .label = o.cancel }) or ui.dismissed(node)) return .cancel;
    if (o.other.len > 0 and w.button(ui, "other", .{ .label = o.other })) return .other;
    return if (w.button(ui, "ok", .{ .label = o.ok, .primary = true })) .ok else .none;
}

pub const Color = struct {
    name: []const u8,
    /// Red, green, blue and alpha, from 0 to 255.
    value: [4]u8,
    /// Let the user choose how opaque it is.
    alpha: bool = false,
    swatches: []const Swatch = &basic,
    disabled: bool = false,

    pub const Swatch = struct { name: []const u8, value: [4]u8 };
    pub const basic = [_]Swatch{
        .{ .name = "Black", .value = .{ 0, 0, 0, 255 } },        .{ .name = "Gray", .value = .{ 128, 128, 128, 255 } },
        .{ .name = "White", .value = .{ 255, 255, 255, 255 } },  .{ .name = "Red", .value = .{ 200, 40, 40, 255 } },
        .{ .name = "Orange", .value = .{ 230, 130, 30, 255 } },  .{ .name = "Yellow", .value = .{ 240, 200, 50, 255 } },
        .{ .name = "Green", .value = .{ 60, 150, 70, 255 } },    .{ .name = "Blue", .value = .{ 50, 100, 200, 255 } },
        .{ .name = "Purple", .value = .{ 130, 80, 180, 255 } },  .{ .name = "Brown", .value = .{ 130, 90, 60, 255 } },
    };
};

/// A button with a color, which opens a panel to choose another one: common
/// ones, sliders, or its number. Returns the new color.
pub fn color(ui: *Ui, key: anytype, o: Color) ?[4]u8 {
    const Picker = struct {
        open: bool = false,
        entered: bool = false,
        /// Grays have no hue, and black has no saturation, so remember them.
        hsv: [3]f32 = .{ 0, 0, 0 },
        text: [16]u8 = undefined,
        /// Of unfinished text.
        len: ?u8 = null,
    };
    const node = ui.begin(key, .box, comptime look: {
        var p = w.button_look;
        p.min_width = 56;
        p.padding = .{ .axis = .{ 5, 6 } };
        break :look p;
    });
    defer ui.end();
    const s = ui.state("picker", Picker, .{});
    node.props.name = o.name;
    node.props.value = hex(ui, o.value);
    if (ui.clicked(node)) s.* = .{ .open = !s.open };
    node.props.states = ui_mod.states(.{ .expanded = s.open, .disabled = o.disabled });
    const shown = ui.add(null, .box, .{ .flex = 1, .height = .{ .number = 18 }, .border_radius = 3 });
    ui.look(shown).background = .{ .literal = hex(ui, o.value) };
    if (!s.open or o.disabled) return null;

    const panel = ui.begin("panel", .box, comptime look: {
        var p = w.sheet_look;
        p.role = .dialog;
        p.width = .{ .number = 240 };
        p.padding = .{ .uniform = 12 };
        p.gap = 8;
        p.place = .{ .gap = 4 };
        break :look p;
    });
    defer ui.end();
    ui.extra(panel).layer = ui.host.layers.floating;
    ui.extra(panel).source = node.id;
    panel.props.name = o.name;
    var next: ?[4]u8 = null;

    _ = ui.begin(null, .box, .{ .direction = .row, .wrap = true, .gap = 6 });
    for (o.swatches, 0..) |swatch, i| {
        ui.group(i);
        defer ui.endGroup();
        const one = ui.add("swatch", .box, .{ .width = .{ .number = 32 }, .height = .{ .number = 32 }, .border_radius = 5, .border = .{ .width = .{ .uniform = 1 }, .color = .token(Token.border) }, .interactive = .clickable, .role = .button });
        ui.look(one).background = .{ .literal = hex(ui, swatch.value) };
        one.props.name = swatch.name;
        one.props.states = ui_mod.states(.{ .selected = std.mem.eql(u8, &swatch.value, &o.value) });
        if (ui.clicked(one)) next = swatch.value;
        if (!s.entered and i == 0) {
            ui.focus(one);
            s.entered = true;
        }
    }
    ui.end();

    if (!std.mem.eql(u8, &rgb(s.hsv, o.value[3]), &o.value)) s.hsv = hsv(o.value, s.hsv);
    const parts = [_]struct { name: []const u8, max: f32, unit: []const u8 }{ .{ .name = "Hue", .max = 360, .unit = "°" }, .{ .name = "Saturation", .max = 100, .unit = "%" }, .{ .name = "Brightness", .max = 100, .unit = "%" } };
    for (parts, &s.hsv) |part, *v| if (slide(ui, part.name, v.*, part.max, part.unit)) |to| {
        v.* = to;
        next = rgb(s.hsv, o.value[3]);
    };
    if (o.alpha) if (slide(ui, "Opacity", @as(f32, @floatFromInt(o.value[3])) / 2.55, 100, "%")) |to| {
        next = o.value;
        next.?[3] = @intFromFloat(@round(to * 2.55));
    };

    const typed = if (s.len) |n| s.text[0..n] else null;
    const good = if (typed) |text| read(text, o) else null;
    const line = ui.begin(null, .box, .{ .direction = .row, .@"align" = .center, .gap = 8 });
    _ = line;
    ui.look(w.text(ui, "Hex")).width = .{ .number = 74 };
    const field = w.fieldNode(ui, "hex", .{ .name = "Hex", .value = ui.arena.dupe(u8, typed orelse hex(ui, o.value)) catch "", .invalid = typed != null and good == null });
    ui.look(field).flex = 1;
    ui.end();
    if (typed != null and !ui.focused(field)) {
        s.len = null;
        ui.refresh();
    }
    if (ui.edited(field)) |now| if (now.len <= s.text.len) {
        @memcpy(s.text[0..now.len], now);
        s.len = @intCast(now.len);
        if (read(now, o)) |v| next = v;
    };
    if (ui.dismissed(panel)) s.open = false;
    const v = next orelse return null;
    return if (std.mem.eql(u8, &v, &o.value)) null else v;
}

fn slide(ui: *Ui, name: []const u8, value: f32, max: f32, unit: []const u8) ?f32 {
    _ = ui.begin(null, .box, .{ .direction = .row, .@"align" = .center, .gap = 8 });
    defer ui.end();
    ui.look(w.text(ui, name)).width = .{ .number = 74 };
    ui.group(name);
    defer ui.endGroup();
    const box = ui.begin(null, .box, .{ .flex = 1 });
    _ = box;
    defer ui.end();
    return w.slider(ui, "slider", .{ .name = name, .value = value, .max = max, .label = std.fmt.allocPrint(ui.arena, "{d:.0}{s}", .{ value, unit }) catch "" });
}

fn hex(ui: *Ui, c: [4]u8) []const u8 {
    const all = std.fmt.allocPrint(ui.arena, "#{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{ c[0], c[1], c[2], c[3] }) catch return "#000000";
    return if (c[3] == 255) all[0..7] else all;
}

/// `#rgb`, `#rrggbb` or `#rrggbbaa`, also without the `#`.
fn read(text: []const u8, o: Color) ?[4]u8 {
    const all = std.mem.trimStart(u8, std.mem.trim(u8, text, " "), "#");
    const short = all.len == 3;
    if (!short and all.len != 6 and !(all.len == 8 and o.alpha)) return null;
    var out: [4]u8 = .{ 0, 0, 0, o.value[3] };
    for (0..if (short) 3 else all.len / 2) |i| {
        const high = std.fmt.charToDigit(all[if (short) i else i * 2], 16) catch return null;
        const low = std.fmt.charToDigit(all[if (short) i else i * 2 + 1], 16) catch return null;
        out[i] = high * 16 + low;
    }
    return out;
}

fn hsv(c: [4]u8, before: [3]f32) [3]f32 {
    var v: [3]f32 = undefined;
    for (&v, c[0..3]) |*x, byte| x.* = @as(f32, @floatFromInt(byte)) / 255;
    const max = @max(v[0], v[1], v[2]);
    const spread = max - @min(v[0], v[1], v[2]);
    if (max == 0) return .{ before[0], before[1], 0 };
    if (spread == 0) return .{ before[0], 0, max * 100 };
    const sixth = if (max == v[0]) @mod((v[1] - v[2]) / spread, 6) else if (max == v[1]) (v[2] - v[0]) / spread + 2 else (v[0] - v[1]) / spread + 4;
    return .{ sixth * 60, spread / max * 100, max * 100 };
}

fn rgb(from: [3]f32, alpha: u8) [4]u8 {
    const top = from[2] / 100;
    const spread = top * from[1] / 100;
    var out: [4]u8 = .{ 0, 0, 0, alpha };
    for ([_]f32{ 5, 3, 1 }, out[0..3]) |n, *o| {
        const k = @mod(n + from[0] / 60, 6);
        o.* = @intFromFloat(@round(255 * (top - spread * std.math.clamp(@min(k, 4 - k), 0, 1))));
    }
    return out;
}
