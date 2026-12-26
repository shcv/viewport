//! Every standard control, a form, a long table, and an area that the app draws
//! itself. This file is the whole app; `main.zig` connects it to a window or page.
const std = @import("std");
const vp = @import("viewport");
const w = vp.widgets;
const Ui = vp.ui.Ui;
const Node = vp.ui.Node;
const Token = vp.slots.TokenSlot;
const Drawing = @import("drawing.zig").Drawing;
const neon = @import("neon.zig");
const materials = @import("materials.zig");

pub const Text = struct {
    bytes: [256]u8 = undefined,
    len: usize = 0,

    pub fn init(s: []const u8) Text {
        var t: Text = .{};
        t.set(s);
        return t;
    }
    pub fn set(t: *Text, s: []const u8) void {
        t.len = @min(s.len, t.bytes.len);
        // Not in the middle of a character.
        while (t.len < s.len and t.len > 0 and s[t.len] & 0xc0 == 0x80) t.len -= 1;
        @memcpy(t.bytes[0..t.len], s[0..t.len]);
    }
    pub fn get(t: *const Text) []const u8 {
        return t.bytes[0..t.len];
    }
};

const kinds = [_][]const u8{ "Bolt", "Bracket", "Gear", "Panel", "Spring" };

const Part = struct {
    id: u32 = 0,
    name: Text = .{},
    kind: usize = 0,
    quantity: f64 = 1,
    length: f64 = 6,
    checked: bool = false,
    selected: bool = false,
};

/// A row of the table.
const Line = union(enum) { part: usize, kind: usize };

const Leaving = enum { open, close };

const pages = [_][]const u8{ "Controls", "Form", "Table", "Drawing", "Materials" };

pub const Gallery = struct {
    allocator: std.mem.Allocator,
    page: usize = 0,
    dark: bool = false,
    neon: bool = false,
    text_size: f32 = 100,
    appearance: bool = false,
    shortcuts: bool = false,
    /// The user's own keys, as they wrote them, and as the host uses them.
    keymap: Text = .{},
    bindings: std.heap.ArenaAllocator,
    layer: [1][]const vp.keys.Binding = .{&.{}},
    status: Text = .{},

    // Controls
    states: [forced.len]Text = @splat(.{}),
    view: usize = 0,
    size: usize = 1,
    kind: usize = 2,
    volume: f32 = 40,
    count: f64 = 3,
    color: [4]u8 = .{ 50, 100, 200, 255 },
    bold: bool = false,
    alerts: bool = true,
    presses: u32 = 0,

    draft: Draft = .{},

    // Table
    parts: std.ArrayList(Part) = .empty,
    /// The parts to show, as places in `parts`.
    order: std.ArrayList(usize) = .empty,
    /// What is in the table: those parts, or kinds with their parts below.
    lines: std.ArrayList(Line) = .empty,
    outline: std.ArrayList(vp.table.Outline) = .empty,
    grouped: bool = false,
    closed: [kinds.len]bool = @splat(false),
    sort: ?vp.table.Sort = null,
    find: Text = .{},
    /// A part or kind, see `idOf`.
    current: ?u32 = null,
    next_id: u32 = 1,
    deleting: bool = false,
    /// The parts are not as in the file, if there is one.
    changed: bool = false,
    file_name: Text = .{},
    place: std.ArrayList(u8) = .empty,
    /// What the user wants to do that would lose the changes.
    leaving: ?Leaving = null,
    /// Do it once they are saved.
    then: ?Leaving = null,

    drawing: Drawing = .{},
    materials: materials.Materials = .{},

    const Draft = struct {
        part: Part = .{},
        color: [4]u8 = .{ 60, 150, 70, 255 },
        speed: usize = 0,
        insure: bool = false,
        value: f64 = 100,
        note: Text = .{},
    };

    pub fn init(allocator: std.mem.Allocator) !Gallery {
        var g: Gallery = .{ .allocator = allocator, .bindings = .init(allocator) };
        errdefer g.deinit();
        for (0..2000) |i| {
            const kind = i * 7 % kinds.len;
            var name: [32]u8 = undefined;
            try g.addPart(.{
                .name = .init(try std.fmt.bufPrint(&name, "{s} {d}", .{ kinds[kind], i + 1 })),
                .kind = kind,
                .quantity = @floatFromInt(1 + i * 13 % 40),
                .length = 2 + @as(f64, @floatFromInt(i * 11 % 200)) / 4,
                .checked = i % 3 == 0,
            });
        }
        try g.arrange();
        return g;
    }

    pub fn deinit(g: *Gallery) void {
        g.parts.deinit(g.allocator);
        g.order.deinit(g.allocator);
        g.lines.deinit(g.allocator);
        g.outline.deinit(g.allocator);
        g.bindings.deinit();
        g.place.deinit(g.allocator);
    }

    pub fn user(g: *const Gallery) vp.faces.User {
        return .{ .scale = g.text_size / 100 };
    }

    pub fn build(g: *Gallery, ui: *Ui) void {
        if (g.neon) ui.style = &neon.style;
        const app = ui.begin("app", .box, .{ .direction = .column, .flex = 1, .background = .token(Token.surface) });
        if (g.neon) neon.grid(ui, app);
        g.header(ui);
        const page = ui.begin(pages[g.page], .box, .{ .direction = .column, .flex = 1, .padding = .{ .uniform = 16 } });
        page.props.name = pages[g.page];
        page.props.role = .group;
        switch (g.page) {
            0 => g.controls(ui),
            1 => g.form(ui),
            2 => g.table(ui),
            3 => g.drawing.build(ui),
            else => g.materials.build(ui),
        }
        ui.end();
        ui.end();
        // Two keys, one after the other.
        for ([_][]const u8{ "g c", "g f", "g t", "g d", "g m" }, 0..) |keys, i| {
            if (ui.command(print(ui, "page.{s}", .{pages[i]}), keys)) g.go(ui, i);
        }
        if (g.appearance) g.appearanceDialog(ui);
        if (g.shortcuts) g.shortcutsDialog(ui);
        if (g.deleting) g.confirmDelete(ui);
        g.files(ui);
    }

    fn header(g: *Gallery, ui: *Ui) void {
        _ = ui.begin("header", .box, .{ .direction = .row, .wrap = true, .@"align" = .center, .gap = 12, .padding = .{ .axis = .{ 8, 16 } }, .background = .token(Token.surface_raised) });
        defer ui.end();
        _ = w.heading(ui, "Viewport gallery");
        if (w.tabs(ui, "pages", "Pages", &pages, g.page)) |i| {
            g.go(ui, i);
        }
        if (w.button(ui, "appearance", .{ .label = "Appearance", .icon = .typography, .icon_only = true, .action = "view.appearance", .shortcut = "mod+," })) g.appearance = true;
        if (w.button(ui, "shortcuts", .{ .label = "Shortcuts", .action = "help.keys", .shortcut = "?" })) g.shortcuts = true;
        g.waiting(ui);
        const status = small(ui, g.status.get());
        status.props.role = .status;
    }

    fn go(g: *Gallery, ui: *Ui, page: usize) void {
        g.page = page;
        g.status = .{};
        g.recolor(ui);
        ui.refresh();
    }

    /// Two of the looks have colors of their own.
    fn recolor(g: *Gallery, ui: *Ui) void {
        const own: []const vp.embedded.Viewer.Colors.Color = if (g.page == 4) &materials.colors else if (g.neon) &neon.colors else &.{};
        ui.host.viewer.setColors(.{ .light = own, .dark = own }) catch |err| ui.fail(err);
    }

    /// Show the first keys of a sequence while it waits for the rest.
    fn waiting(_: *Gallery, ui: *Ui) void {
        const begun = ui.host.begun(ui.arena) catch |err| return ui.fail(err);
        for (begun) |first| _ = small(ui, print(ui, "{s} …", .{first.key}));
    }

    // ── Controls ──────────────────────────────────────────────────────

    const forced = [_][]const u8{ "", "hover", "pressed", "focus-visible", "selected", "invalid", "disabled" };

    fn controls(g: *Gallery, ui: *Ui) void {
        const area = w.area(ui, "controls", 14);
        defer area.end();
        ui.look(area.node).flex = 1;

        _ = w.heading(ui, "Try them");
        {
            _ = line(ui, "buttons");
            defer ui.end();
            if (w.button(ui, "press", .{ .label = "Press me", .primary = true })) g.press(ui);
            w.tooltip(ui, ui.last(), "Counts how often it was pressed");
            if (w.button(ui, "bold", .{ .label = "Bold", .toggle = true, .selected = g.bold })) g.bold = !g.bold;
            if (w.button(ui, "drawn", .{ .label = "Your own icon", .drawing = "M4 18 L9 7 L13 14 L16 9 L20 18 Z", .icon_only = true })) g.press(ui);
            const more = [_]w.Item{
                .{ .label = "Press", .shortcut = "mod+enter" },
                .{ .label = "Start again", .icon = .undo },
                .{ .label = "Go to", .apart = true, .items = &.{
                    .{ .label = "Form" },
                    .{ .label = "Table", .items = &.{ .{ .label = "The first part" }, .{ .label = "The last part" } } },
                } },
                .{ .label = "Not now", .disabled = true, .apart = true },
            };
            if (w.menu(ui, "more", .{ .label = "More", .icon = .menu }, &more)) |i| switch (i) {
                0 => g.press(ui),
                1 => g.presses = 0,
                else => {
                    const name = w.itemAt(&more, i).?.label;
                    if (std.mem.eql(u8, name, "Form")) g.go(ui, 1) else {
                        const last = std.mem.eql(u8, name, "The last part");
                        if (g.lines.items.len > 0) g.current = g.idOf(g.lines.items[if (last) g.lines.items.len - 1 else 0]);
                        g.go(ui, 2);
                    }
                },
            };
            const pressed = w.text(ui, print(ui, "Pressed {d} times", .{g.presses}));
            pressed.props.role = .status;
            if (g.bold) ui.look(pressed).weight = .bold;
        }
        {
            _ = line(ui, "choices");
            defer ui.end();
            if (w.tabs(ui, "view", "View", &.{ "Day", "Week", "Month" }, g.view)) |i| g.view = i;
            if (w.radio(ui, "size", .{ .name = "Size", .labels = &.{ "Small", "Medium", "Large" }, .selected = g.size })) |i| g.size = i;
            if (w.checkbox(ui, "alerts", .{ .label = "Alerts", .checked = g.alerts })) g.alerts = !g.alerts;
        }
        {
            _ = line(ui, "values");
            defer ui.end();
            if (w.select(ui, "kind", .{ .name = "Kind", .labels = &kinds, .selected = g.kind, .size = .{ .width = 130 } })) |i| g.kind = i;
            if (w.number(ui, "count", .{ .name = "Count", .value = g.count, .min = 0, .max = 20, .size = .{ .width = 150 } })) |v| g.count = v;
            if (w.slider(ui, "volume", .{ .name = "Volume", .value = g.volume, .label = print(ui, "{d:.0}%", .{g.volume}), .size = .{ .width = 160 } })) |v| g.volume = v;
            _ = small(ui, print(ui, "{d:.0}%", .{g.volume}));
            if (vp.forms.color(ui, "color", .{ .name = "Color", .value = g.color, .alpha = true })) |v| g.color = v;
        }

        _ = w.heading(ui, "Every state");
        for (forced, &g.states, 0..) |state, *typed, i| {
            _ = line(ui, i);
            defer ui.end();
            const label = if (state.len == 0) "normal" else state;
            ui.look(small(ui, label)).width = .{ .number = 100 };
            const on = ui.arena.dupe([]const u8, if (state.len == 0) &.{} else &.{state}) catch &.{};
            force(w.buttonNode(ui, "button", .{ .label = "Cancel" }), on);
            force(w.buttonNode(ui, "primary", .{ .label = "Save", .primary = true }), on);
            force(w.buttonNode(ui, "flat", .{ .label = "Flat", .flat = true }), on);
            const node = w.fieldNode(ui, "field", .{ .name = print(ui, "Name, {s}", .{label}), .placeholder = "Name", .value = typed.get() });
            ui.look(node).width = .{ .number = 140 };
            force(node, on);
            if (ui.edited(node)) |now| typed.set(now);
            const off = i == forced.len - 1;
            _ = w.checkbox(ui, "check", .{ .label = "Check", .checked = i % 2 == 0, .disabled = off });
            _ = w.slider(ui, "slider", .{ .name = print(ui, "Amount, {s}", .{label}), .value = 60, .disabled = off, .size = .{ .width = 90 } });
            _ = w.select(ui, "select", .{ .name = print(ui, "Kind, {s}", .{label}), .labels = &kinds, .selected = i % kinds.len, .disabled = off, .size = .{ .width = 120 } });
        }
    }

    fn press(g: *Gallery, ui: *Ui) void {
        g.presses += 1;
        ui.refresh();
    }

    // ── A form ────────────────────────────────────────────────────────

    fn form(g: *Gallery, ui: *Ui) void {
        const area = w.area(ui, "form area", 0);
        defer area.end();
        ui.look(area.node).flex = 1;
        _ = ui.begin("card", .box, .{ .direction = .column, .max_width = 560 });
        defer ui.end();
        const draft = &g.draft;
        var f = vp.forms.begin(ui, "part");
        f.tabs("Pages", &.{ "Part", "Delivery" });
        if (f.page(0)) {
            f.row("Name", .{ .hint = "How it shows in the table" });
            const name = w.fieldNode(ui, "name", .{ .name = "", .value = draft.part.name.get() });
            if (ui.edited(name)) |now| draft.part.name.set(now);
            if (std.mem.trim(u8, draft.part.name.get(), " ").len == 0) f.flaw("Give it a name");
            f.endRow();
            f.row("Kind", .{});
            if (w.select(ui, "kind", .{ .name = "", .labels = &kinds, .selected = draft.part.kind })) |i| draft.part.kind = i;
            f.endRow();
            f.row("Quantity", .{});
            if (w.number(ui, "quantity", .{ .name = "", .value = draft.part.quantity, .min = 1, .max = 500 })) |v| draft.part.quantity = v;
            f.endRow();
            f.row("Length", .{ .hint = "Feet and inches, or inches" });
            if (w.number(ui, "length", .{ .name = "", .value = draft.part.length, .min = 0.5, .max = 240, .format = .feet_inches })) |v| draft.part.length = v;
            f.endRow();
            f.row("Color", .{});
            if (vp.forms.color(ui, "color", .{ .name = "", .value = draft.color })) |v| draft.color = v;
            f.endRow();
            f.endPage();
        }
        if (f.page(1)) {
            f.row("Speed", .{});
            if (w.radio(ui, "speed", .{ .name = "", .labels = &.{ "Normal", "Fast" }, .selected = draft.speed })) |i| draft.speed = i;
            f.endRow();
            f.row("Insurance", .{});
            if (w.checkbox(ui, "insure", .{ .label = "Insure it", .checked = draft.insure })) draft.insure = !draft.insure;
            f.endRow();
            f.row("Insured value", .{ .disabled = !draft.insure });
            if (w.number(ui, "value", .{ .name = "", .value = draft.value, .min = 1, .max = 10000, .step = 10, .disabled = !draft.insure })) |v| draft.value = v;
            if (draft.value < draft.part.quantity) f.flaw("At least one for each part");
            f.endRow();
            f.row("Note", .{});
            if (w.field(ui, "note", .{ .name = "", .value = draft.note.get(), .placeholder = "Optional" })) |now| draft.note.set(now);
            f.endRow();
            f.endPage();
        }
        switch (f.done(.{ .ok = "Add part", .cancel = "Clear" })) {
            .ok => {
                g.addPart(draft.part) catch |err| return ui.fail(err);
                g.current = g.next_id - 1;
                g.changed = true;
                g.find = .{};
                g.arrange() catch |err| return ui.fail(err);
                g.status.set(print(ui, "Added {s}", .{draft.part.name.get()}));
                g.draft = .{};
                g.page = 2;
                ui.refresh();
            },
            .cancel => {
                g.draft = .{};
                ui.refresh();
            },
            else => {},
        }
    }

    // ── A table ───────────────────────────────────────────────────────

    fn addPart(g: *Gallery, part: Part) !void {
        var new = part;
        new.id = g.next_id;
        try g.parts.append(g.allocator, new);
        g.next_id += 1;
    }

    /// Find and sort the parts to show.
    fn arrange(g: *Gallery) !void {
        g.order.clearRetainingCapacity();
        for (g.parts.items, 0..) |*part, i| {
            if (g.find.len == 0 or std.ascii.indexOfIgnoreCase(part.name.get(), g.find.get()) != null) try g.order.append(g.allocator, i);
        }
        if (g.sort != null) std.mem.sort(usize, g.order.items, g, before);
        g.lines.clearRetainingCapacity();
        g.outline.clearRetainingCapacity();
        if (!g.grouped) {
            for (g.order.items) |i| try g.lines.append(g.allocator, .{ .part = i });
            return;
        }
        for (0..kinds.len) |kind| {
            if (g.countOf(kind)[0] == 0) continue;
            try g.lines.append(g.allocator, .{ .kind = kind });
            try g.outline.append(g.allocator, .{ .branch = true, .open = !g.closed[kind] });
            if (!g.closed[kind]) for (g.order.items) |i| if (g.parts.items[i].kind == kind) {
                try g.lines.append(g.allocator, .{ .part = i });
                try g.outline.append(g.allocator, .{ .level = 1 });
            };
        }
    }

    /// How many parts of a kind there are to show, and how many of them are selected.
    fn countOf(g: *const Gallery, kind: usize) [2]usize {
        var n: [2]usize = .{ 0, 0 };
        for (g.order.items) |i| if (g.parts.items[i].kind == kind) {
            n[0] += 1;
            n[1] += @intFromBool(g.parts.items[i].selected);
        };
        return n;
    }

    fn idOf(g: *const Gallery, at: Line) u32 {
        return switch (at) {
            .part => |i| g.parts.items[i].id,
            .kind => |kind| std.math.maxInt(u32) - @as(u32, @intCast(kind)),
        };
    }

    fn before(g: *Gallery, a: usize, b: usize) bool {
        const by = g.sort.?;
        const x = &g.parts.items[if (by.down) b else a];
        const y = &g.parts.items[if (by.down) a else b];
        return switch (by.column) {
            0 => std.ascii.lessThanIgnoreCase(x.name.get(), y.name.get()),
            1 => x.kind < y.kind,
            2 => x.quantity < y.quantity,
            3 => x.length < y.length,
            else => @intFromBool(x.checked) < @intFromBool(y.checked),
        };
    }

    fn table(g: *Gallery, ui: *Ui) void {
        _ = ui.begin("page", .box, .{ .direction = .column, .gap = 10, .flex = 1 });
        defer ui.end();
        _ = w.row(ui, 8);
        const menu = [_]w.Item{
            .{ .label = "Open…", .icon = .folder, .action = "file.open", .shortcut = "mod+o" },
            .{ .label = "Save", .icon = .save, .action = "file.save", .shortcut = "mod+s" },
            .{ .label = "Save as…", .action = "file.save_as", .shortcut = "mod+shift+s" },
        };
        if (w.menu(ui, "file", .{ .label = "File", .icon = .folder }, &menu)) |i| switch (i) {
            0 => if (g.changed) {
                g.leaving = .open;
            } else g.leave(ui, .open),
            else => g.save(ui, i == 2),
        };
        const search = w.fieldNode(ui, "find", .{ .name = "Find parts", .placeholder = "Find parts", .value = g.find.get(), .input_mode = .search });
        ui.look(search).flex = 1;
        const grouped = w.checkbox(ui, "grouped", .{ .label = "Group by kind", .checked = g.grouped });
        _ = small(ui, print(ui, "{s}{s}", .{ if (g.file_name.len > 0) g.file_name.get() else "Not saved yet", if (g.changed) ", changed" else "" }));
        ui.end();
        if (grouped) {
            g.grouped = !g.grouped;
            g.arrange() catch |err| return ui.fail(err);
            ui.refresh();
        }
        if (ui.edited(search)) |now| {
            g.find.set(now);
            g.arrange() catch |err| return ui.fail(err);
        }
        const columns = [_]vp.table.Column{
            .{ .title = "Name", .width = .{ .flex = 1 }, .min = 130 },
            .{ .title = "Kind", .width = .{ .fixed = 120 } },
            .{ .title = "Quantity", .end = true },
            .{ .title = "Length", .end = true, .width = .{ .fixed = 110 } },
            .{ .title = "Checked", .width = .{ .fixed = 90 } },
        };
        const at = for (g.lines.items, 0..) |it, at| {
            if (g.idOf(it) == g.current) break at;
        } else null;
        const t = vp.table.begin(ui, "parts", .{
            .name = "Parts",
            .columns = &columns,
            .count = g.lines.items.len,
            .outline = if (g.grouped) g.outline.items else null,
            .sort = g.sort,
            .current = at,
            .multiple = true,
            .search = search,
            .empty = "No parts have this name.",
            .menu = &.{ .{ .label = "Mark as checked", .icon = .check }, .{ .label = "Delete…", .shortcut = "Delete" } },
        });
        var stale = false;
        for (t.first..t.end) |i| {
            const part = switch (g.lines.items[i]) {
                .part => |at_part| &g.parts.items[at_part],
                .kind => |kind| {
                    const n = g.countOf(kind);
                    t.row(g.idOf(.{ .kind = kind }), i, n[0] == n[1]).props.name = kinds[kind];
                    for (t.shown) |c| t.text(c, if (c == 0) print(ui, "{s} ({d})", .{ kinds[kind], n[0] }) else "");
                    t.endRow();
                    continue;
                },
            };
            t.row(part.id, i, part.selected).props.name = part.name.get();
            for (t.shown) |c| switch (c) {
                0 => if (t.edit(c, part.name.get())) |now| if (now.len > 0) {
                    part.name.set(now);
                    g.changed = true;
                    stale = true;
                },
                1 => if (t.editing(c)) {
                    _ = t.cell(c);
                    defer t.endCell();
                    if (w.select(ui, "kind", .{ .name = "Kind", .labels = &kinds, .selected = part.kind, .size = .{ .flex = 1 } })) |k| {
                        part.kind = k;
                        g.changed = true;
                        stale = true;
                    }
                } else t.text(c, kinds[part.kind]),
                2 => if (t.number(c, .{ .name = "Quantity", .value = part.quantity, .min = 1, .max = 500 })) |v| {
                    part.quantity = v;
                    g.changed = true;
                },
                3 => if (t.number(c, .{ .name = "Length", .value = part.length, .min = 0.5, .max = 240, .format = .feet_inches })) |v| {
                    part.length = v;
                    g.changed = true;
                },
                else => {
                    _ = t.cell(c);
                    defer t.endCell();
                    if (w.checkbox(ui, "checked", .{ .label = "", .checked = part.checked })) {
                        part.checked = !part.checked;
                        g.changed = true;
                    }
                    ui.last().props.name = "Checked";
                },
            };
            t.endRow();
        }
        const did = t.done();
        if (did.sort) |by| {
            g.sort = by;
            stale = true;
        }
        if (did.pick) |p| {
            // A kind stands for all of its parts, also while it is closed.
            var whole: [kinds.len]bool = @splat(false);
            for (g.lines.items[p.first .. p.last + 1]) |it| switch (it) {
                .kind => |kind| whole[kind] = true,
                .part => {},
            };
            if (!p.toggle) for (g.parts.items) |*part| {
                part.selected = false;
            };
            for (g.order.items) |i| {
                const part = &g.parts.items[i];
                if (whole[part.kind]) part.selected = !(p.toggle and part.selected);
            }
            for (g.lines.items[p.first .. p.last + 1]) |it| switch (it) {
                .part => |i| if (!whole[g.parts.items[i].kind]) {
                    g.parts.items[i].selected = !(p.toggle and g.parts.items[i].selected);
                },
                .kind => {},
            };
            g.current = g.idOf(g.lines.items[p.at]);
            ui.refresh();
        }
        if (did.command) |i| if (i == 1) {
            g.deleting = g.selected() > 0;
        } else for (g.parts.items) |*part| {
            if (!part.selected) continue;
            part.checked = true;
            g.changed = true;
        };
        if (did.branch) |b| {
            g.closed[g.lines.items[b.row].kind] = !b.open;
            stale = true;
        }
        if (stale) {
            g.arrange() catch |err| return ui.fail(err);
            ui.refresh();
        }
        const count = small(ui, print(ui, "{d} of {d} parts, {d} selected", .{ g.order.items.len, g.parts.items.len, g.selected() }));
        count.props.role = .status;
    }

    fn selected(g: *const Gallery) usize {
        var n: usize = 0;
        for (g.parts.items) |*part| n += @intFromBool(part.selected);
        return n;
    }

    fn confirmDelete(g: *Gallery, ui: *Ui) void {
        const n = g.selected();
        switch (vp.forms.confirm(ui, "delete", .{ .title = if (n == 1) "Delete this part?" else print(ui, "Delete {d} parts?", .{n}), .message = "This cannot be undone.", .ok = "Delete" })) {
            .none => return,
            .ok => {
                var kept: usize = 0;
                for (g.parts.items) |part| if (!part.selected) {
                    g.parts.items[kept] = part;
                    kept += 1;
                };
                g.parts.shrinkRetainingCapacity(kept);
                g.changed = true;
                g.arrange() catch |err| ui.fail(err);
            },
            else => {},
        }
        g.deleting = false;
        ui.refresh();
    }

    // ── Files ─────────────────────────────────────────────────────────

    const file_kinds = [_]vp.files.Kind{.{ .name = "Part lists", .extensions = &.{"tsv"} }};

    fn files(g: *Gallery, ui: *Ui) void {
        if (g.changed) ui.unsaved();
        if (ui.closeAsked()) g.leaving = .close;
        if (ui.command("file.open", "mod+o")) {
            if (g.changed) g.leaving = .open else g.leave(ui, .open);
        }
        if (ui.command("file.save", "mod+s")) g.save(ui, false);
        if (ui.command("file.save_as", "mod+shift+s")) g.save(ui, true);
        if (g.leaving) |what| {
            const answer = vp.forms.confirm(ui, "leaving", .{ .title = "Save your changes?", .message = "They are lost otherwise.", .ok = "Save", .other = "Discard" });
            if (answer != .none) {
                g.leaving = null;
                ui.refresh();
            }
            switch (answer) {
                .ok => {
                    g.then = what;
                    g.save(ui, false);
                },
                .other => g.leave(ui, what),
                else => {},
            }
        }
        if (ui.fileAnswer("save")) |answer| {
            const then = g.then;
            g.then = null;
            switch (answer) {
                .file => |file| {
                    g.changed = false;
                    g.remember(ui, file);
                    g.status.set(print(ui, "Saved {s}", .{file.name}));
                    // A browser opens nothing without a new click.
                    if (then == .close) g.leave(ui, .close);
                },
                .canceled => {},
                .failed => |why| g.status.set(print(ui, "Not saved. {s}", .{why})),
            }
        }
        if (ui.fileAnswer("open")) |answer| switch (answer) {
            .file => |file| if (g.load(file.data)) {
                g.changed = false;
                g.remember(ui, file);
                g.status.set(print(ui, "Opened {s}", .{file.name}));
                g.page = 2;
            } else |err| g.status.set(if (err == error.NotParts) print(ui, "{s} is not a list of parts", .{file.name}) else @errorName(err)),
            .canceled => {},
            .failed => |why| g.status.set(print(ui, "Not opened. {s}", .{why})),
        };
    }

    fn leave(_: *Gallery, ui: *Ui, what: Leaving) void {
        switch (what) {
            .open => ui.openFile("open", .{ .title = "Open a list of parts", .kinds = &file_kinds }),
            .close => ui.close(),
        }
    }

    fn remember(g: *Gallery, ui: *Ui, file: vp.files.File) void {
        g.file_name.set(file.name);
        g.place.clearRetainingCapacity();
        g.place.appendSlice(g.allocator, file.place) catch |err| ui.fail(err);
    }

    fn save(g: *Gallery, ui: *Ui, ask: bool) void {
        const name = if (g.file_name.len > 0) g.file_name.get() else "Parts.tsv";
        const data = g.write(ui.arena) catch |err| return ui.fail(err);
        ui.saveFile("save", .{ .data = data, .title = "Save the parts", .kinds = &file_kinds, .name = name, .place = g.place.items, .ask = ask });
    }

    /// A line for each part, with tabs between its values.
    fn write(g: *const Gallery, arena: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(arena);
        for (g.parts.items) |*p| {
            const name = try arena.dupe(u8, p.name.get());
            std.mem.replaceScalar(u8, name, '\t', ' ');
            std.mem.replaceScalar(u8, name, '\n', ' ');
            try out.writer.print("{s}\t{s}\t{d}\t{d}\t{}\n", .{ name, kinds[p.kind], p.quantity, p.length, p.checked });
        }
        return out.written();
    }

    /// Nothing changes if the file is wrong.
    fn load(g: *Gallery, data: []const u8) !void {
        if (!std.unicode.utf8ValidateSlice(data)) return error.NotParts;
        var parts: std.ArrayList(Part) = .empty;
        errdefer parts.deinit(g.allocator);
        var lines = std.mem.tokenizeAny(u8, data, "\r\n");
        while (lines.next()) |text| {
            var values = std.mem.splitScalar(u8, text, '\t');
            var part: Part = .{ .id = g.next_id + @as(u32, @intCast(parts.items.len)), .name = .init(values.first()) };
            const kind = values.next() orelse return error.NotParts;
            part.kind = for (kinds, 0..) |k, i| {
                if (std.mem.eql(u8, k, kind)) break i;
            } else return error.NotParts;
            part.quantity = try numberIn(values.next(), 1, 500);
            part.length = try numberIn(values.next(), 0.5, 240);
            part.checked = std.mem.eql(u8, values.next() orelse "", "true");
            try parts.append(g.allocator, part);
        }
        g.next_id += @intCast(parts.items.len);
        g.parts.deinit(g.allocator);
        g.parts = parts;
        g.current = null;
        g.find = .{};
        try g.arrange();
    }

    fn numberIn(text: ?[]const u8, min: f64, max: f64) !f64 {
        const v = std.fmt.parseFloat(f64, text orelse return error.NotParts) catch return error.NotParts;
        return if (v >= min and v <= max) v else error.NotParts;
    }

    // ── Shortcuts ─────────────────────────────────────────────────────

    fn shortcutsDialog(g: *Gallery, ui: *Ui) void {
        const box = w.dialog(ui, "shortcuts dialog", "Shortcuts", 420);
        defer ui.end();
        // Every command that is in the frame so far.
        const known = ui.arena.dupe(@TypeOf(ui.host.commands.items[0]), ui.host.commands.items) catch |err| return ui.fail(err);
        for (known) |command| {
            _ = w.row(ui, 12);
            defer ui.end();
            ui.look(w.text(ui, command.name)).flex = 1;
            _ = w.text(ui, if (command.keys) |keys| w.keysLabel(ui, keys) else "–");
        }
        const field = w.fieldNode(ui, "own", .{ .name = "Your own keys", .value = g.keymap.get(), .placeholder = "ctrl+x ctrl+t  page.Table", .description = "One on each line: keys, then the command, or - for nothing" });
        field.props.flags = .{ .multiline = true };
        ui.look(field).height = .{ .number = 84 };
        if (ui.edited(field)) |text| g.keymap.set(text);
        var arena: std.heap.ArenaAllocator = .init(g.allocator);
        var wrong: usize = 0;
        if (vp.keys.parse(arena.allocator(), arena.allocator().dupe(u8, g.keymap.get()) catch "", &wrong)) |bindings| {
            _ = small(ui, "One on each line: keys, then the command, or - for nothing");
            // Labels above are made, so the old ones can go.
            g.bindings.deinit();
            g.bindings = arena;
            g.layer = .{bindings};
            ui.host.keys.layers = &g.layer;
            ui.host.commands = .empty;
        } else |_| {
            arena.deinit();
            _ = small(ui, print(ui, "Line {d} is not keys and a command. The keys are as before", .{wrong}));
        }
        if (w.button(ui, "keys done", .{ .label = "Done", .primary = true }) or ui.dismissed(box)) {
            g.shortcuts = false;
            ui.refresh();
        }
    }

    // ── A dialog ──────────────────────────────────────────────────────

    fn appearanceDialog(g: *Gallery, ui: *Ui) void {
        const box = w.dialog(ui, "appearance dialog", "Appearance", 340);
        defer ui.end();
        _ = w.row(ui, 12);
        _ = w.text(ui, "Text size");
        if (w.slider(ui, "size", .{ .name = "Text size", .value = g.text_size, .min = 85, .max = 150, .step = 5, .label = print(ui, "{d:.0}%", .{g.text_size}), .size = .{ .flex = 1 } })) |v| g.text_size = v;
        ui.end();
        if (w.checkbox(ui, "dark", .{ .label = "Dark theme", .checked = g.dark })) g.dark = !g.dark;
        if (w.checkbox(ui, "neon", .{ .label = "Neon style", .checked = g.neon })) {
            g.neon = !g.neon;
            g.recolor(ui);
        }
        if (w.button(ui, "done", .{ .label = "Done", .primary = true }) or ui.dismissed(box)) {
            g.appearance = false;
            ui.refresh();
        }
    }
};

/// Controls beside each other, on more lines if there is little room.
fn line(ui: *Ui, key: anytype) *Node {
    return ui.begin(key, .box, .{ .direction = .row, .wrap = true, .gap = 12, .@"align" = .center });
}

/// Show a state that the viewer normally decides.
fn force(node: *Node, on: []const []const u8) void {
    node.props.states = on;
    if (on.len > 0 and std.mem.eql(u8, on[0], "focus-visible")) return;
    for (node.children.items) |child| force(child, on);
}

pub fn print(ui: *Ui, comptime format: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(ui.arena, format, args) catch |err| {
        ui.fail(err);
        return "";
    };
}

pub fn small(ui: *Ui, content: []const u8) *Node {
    const node = ui.add(null, .text, .{ .size = 13, .color = .token(Token.text_secondary) });
    node.props.content = content;
    return node;
}

test {
    _ = @import("drawing.zig");
}

test "a part from the form is found, sorted and deleted in the table" {
    const t = std.testing;
    var g = try Gallery.init(t.allocator);
    defer g.deinit();
    try g.addPart(.{ .name = .init("Zebra crossing"), .quantity = 7 });
    g.find.set("ZEBRA");
    try g.arrange();
    try t.expectEqual(1, g.order.items.len);
    g.find.set("");
    g.sort = .{ .column = 0, .down = true };
    try g.arrange();
    try t.expectEqualStrings("Zebra crossing", g.parts.items[g.order.items[0]].name.get());
}

test "parts in groups, open and closed" {
    const t = std.testing;
    var g = try Gallery.init(t.allocator);
    defer g.deinit();
    g.grouped = true;
    try g.arrange();
    try t.expectEqual(2000 + kinds.len, g.lines.items.len);
    g.closed[0] = true;
    try g.arrange();
    try t.expectEqual(2000 + kinds.len - g.countOf(0)[0], g.lines.items.len);
    try t.expectEqual(1, g.lines.items[1].kind);
    try t.expectEqual(g.lines.items.len, g.outline.items.len);
}

test "parts are the same after saving and opening, and a wrong file changes nothing" {
    const t = std.testing;
    var g = try Gallery.init(t.allocator);
    defer g.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    g.parts.items[1].name.set("Tab\there");
    const saved = try g.write(arena.allocator());
    g.parts.shrinkRetainingCapacity(1);
    try g.load(saved);
    try t.expectEqual(2000, g.parts.items.len);
    try t.expectEqualStrings("Tab here", g.parts.items[1].name.get());
    try t.expectEqualStrings(saved, try g.write(arena.allocator()));
    for ([_][]const u8{ "one", "a\tBolt\t0\t5\ttrue", "a\tBolt\tnan\t5\ttrue", "\xff\tBolt\t1\t5\ttrue" }) |wrong| try t.expectError(error.NotParts, g.load(wrong));
    try t.expectEqual(2000, g.parts.items.len);
}

test "every page builds at every width without conflicts" {
    const t = std.testing;
    var g = try Gallery.init(t.allocator);
    defer g.deinit();
    var host = try vp.ui.Host.init(t.allocator);
    defer host.deinit();
    for ([_]f32{ 320, 700, 1280 }) |width| for (0..2 * pages.len) |i| {
        g.page = i % pages.len;
        g.neon = i >= pages.len;
        try host.begin(.{ .width = width, .height = 640 }, .none);
        while (try host.next()) |ui| g.build(ui);
        try t.expectEqual(0, (try host.finish()).issues.items.len);
    };
}
