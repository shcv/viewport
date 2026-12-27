//! A table of any length, built only from the public parts of `Ui`. It builds
//! the cells on screen and nothing else, so a frame costs the same with a
//! hundred rows or a million.
//!
//! The app owns the data, its order, and what is selected. The table owns the
//! rest: scrolling, the widths of columns, the current cell, and text that is
//! being typed. Sorting and filtering are the app's, because it knows what its
//! values mean and may have to ask a server.
//!
//!     const t = table.begin(ui, "walls", .{ .name = "Walls", .columns = &columns, .count = order.len, .sort = app.sort });
//!     for (t.first..t.end) |i| {
//!         const wall = &walls[order[i]];
//!         _ = t.row(wall.id, i, wall.id == app.selected);
//!         for (t.shown) |c| switch (c) {
//!             0 => t.text(c, wall.name),
//!             1 => if (t.number(c, .{ .name = "Height", .value = wall.height, .format = .feet_inches })) |v| setHeight(wall, v),
//!             else => unreachable,
//!         };
//!         t.endRow();
//!     }
//!     const did = t.done();
//!     if (did.sort) |s| app.sortBy(s);
//!     if (did.pick) |p| app.selected = walls[order[p.first]].id;
const std = @import("std");
const types = @import("../core/types.zig");
const ui_mod = @import("ui.zig");
const widgets = @import("widgets.zig");
const interaction = @import("../viewer/interaction.zig");
const Window = @import("collection.zig").Window;
const Ui = ui_mod.Ui;
const Node = ui_mod.Node;
const Mod = types.Modifiers;
const states = ui_mod.states;

pub const max_columns = 64;
/// Space on either side of what is in a cell.
const PAD = 8;
/// The part of a header that changes the width.
const GRIP = PAD;
/// Beside the rows, for the scroll bar.
const BAR = 10;
const WIDEST = 480;
/// The longest text that can be edited in a cell.
const MAX_TEXT = 1024;

pub const Column = struct {
    title: []const u8,
    /// Users can change all of them.
    width: union(enum) {
        fixed: f32,
        /// A share of the space that is left over.
        flex: f32,
        /// As wide as the title and the text in the first rows shown. It then
        /// stays, so that columns do not jump while scrolling.
        fit,
    } = .fit,
    min: f32 = 48,
    /// Against the right side, for numbers.
    end: bool = false,
    hidden: bool = false,
    /// A click on the title asks to sort by it.
    sorts: bool = true,
};

/// A row that can have others below it. They come right after it, one level
/// further in, and only while it is open.
pub const Outline = struct {
    level: u16 = 0,
    /// It has rows of its own, now or when opened.
    branch: bool = false,
    open: bool = false,
};

pub const Sort = struct { column: usize, down: bool = false };

pub const Options = struct {
    name: []const u8,
    /// All of them, also those that are hidden, so that numbers stay the same.
    columns: []const Column,
    count: usize,
    row_height: f32 = 32,
    /// One for each row, if some belong to others. The first column then has
    /// an arrow to open and close them, and Left and Right do it there too.
    outline: ?[]const Outline = null,
    /// What the app sorted by, to show it.
    sort: ?Sort = null,
    /// Where the current row is. Give this if the app can put rows in another
    /// order and keeps track of the row by its ID. A new number also scrolls
    /// to that row. Without it, the current cell stays where it is on screen.
    current: ?usize = null,
    /// More than one row can be selected.
    multiple: bool = false,
    /// Shown when there are no rows.
    empty: []const u8 = "",
    /// What can be done with the selected rows, for the right button and the
    /// menu key. A row that is not selected becomes so first.
    menu: []const widgets.Item = &.{},
    /// Rows are added at the end. Someone who looks at the last ones sees the
    /// new ones, and someone who scrolled away stays there.
    follow: bool = false,
    /// Where the app keeps how far it is scrolled, if that should last longer
    /// than the table is on the page. Null at first.
    place: ?*?f64 = null,
    /// A text field that finds rows. Up, Down, Page Up, Page Down and Enter in
    /// it are for the table. Build it before the table.
    search: ?*Node = null,
};

/// The rows that the user selected.
pub const Pick = struct {
    first: usize,
    last: usize,
    /// The one that is now current.
    at: usize,
    /// Select it if it is not, and the reverse, and leave the others. If not
    /// set, these are selected and no others.
    toggle: bool = false,
};

pub const Done = struct {
    sort: ?Sort = null,
    pick: ?Pick = null,
    /// Enter or a double click on this row, in a cell that has nothing to edit.
    open: ?usize = null,
    /// The item chosen in `menu`, or by its shortcut.
    command: ?usize = null,
    /// The user made this column as wide as this.
    resized: ?struct { column: usize, width: f32 } = null,
    /// The user opened or closed this row. Handle it after `pick`, because it
    /// moves the rows below.
    branch: ?struct { row: usize, open: bool } = null,
};

const Edit = struct { row: usize, key: u64, column: usize };

const State = struct {
    window: Window = .{},
    x: f64 = 0,
    /// The element that the rows were in last time.
    body: u32 = 0,
    // The current cell.
    row: usize = 0,
    column: usize = 0,
    head: bool = false,
    /// Where a selection of several rows began.
    anchor: usize = 0,
    given: ?usize = null,
    /// This row was opened or closed when there were so many.
    flipped: ?struct { row: usize, count: usize } = null,
    /// Bring the current cell into view.
    show: bool = false,

    /// Zero until someone or something decides.
    widths: [max_columns]f32 = @splat(0),
    /// Columns that take the width of their text at the next chance.
    fitting: u64 = std.math.maxInt(u64),
    /// The width when its drag began.
    grabbed: f32 = 0,

    edit: ?Edit = null,
    phase: enum { start, waiting, on, commit } = .start,
    typed: bool = false,
    len: usize = 0,
    draft: [MAX_TEXT]u8 = undefined,
};

pub const Table = struct {
    ui: *Ui,
    /// The element, which has the focus while the user moves between cells.
    node: *Node,
    /// The rows to build.
    first: usize,
    end: usize,
    /// The columns to build in each, from left to right.
    shown: []const usize,

    o: Options,
    s: *State,
    /// Every column that is not hidden.
    order: []const usize,
    /// Of each column: its width, and where it starts.
    widths: []const f32,
    starts: []const f32,
    total: f32,
    body: *Node,
    /// The header.
    clip: *Node,
    view: [2]f32 = .{ 0, 0 },
    /// Below the rows, for the bar that shows how far it is scrolled sideways.
    foot: f32 = 0,
    row_look: *const types.Look = undefined,
    /// Shared by all cells of a column.
    looks: []types.Look = &.{},
    extras: []types.Extra = &.{},
    widest: []f32 = &.{},
    /// Its arrow was clicked.
    clicked_branch: ?usize = null,
    /// Text beside an arrow.
    words: types.Look = .{},

    at: struct { row: usize = 0, key: u64 = 0 } = .{},
    /// The current cell, if it was built.
    active: ?*Node = null,
    /// It said that it can be edited.
    editable: bool = false,
    /// The cell that is being changed.
    editor: ?*Node = null,
    row_keys: std.ArrayList(u64) = .empty,
    did: Done = .{},

    // ── Rows and cells ────────────────────────────────────────────────

    /// Open a row. The key is its own ID, so that it keeps its state when the
    /// order changes. Give it a `props.name` if one cell says what it is about.
    pub fn row(t: *Table, key: u64, index: usize, selected: bool) *Node {
        const node = t.ui.begin(key, .box, .{ .role = .row, .interactive = .clickable, .tab_index = -1, .flags = .{ .preserve_focus = true } });
        node.look = t.row_look;
        if (t.ui.style.finish) |finish| finish(t.ui, node, .table_row);
        const o: Outline = if (t.o.outline) |all| all[index] else .{};
        node.props.states = states(.{ .selected = selected, .expanded = o.branch and o.open });
        t.ui.extra(node).collection = .{ .row = std.math.lossyCast(u32, index + 2), .level = if (t.o.outline != null) o.level + 1 else 0, .branch = o.branch };
        t.at = .{ .row = index, .key = key };
        t.row_keys.append(t.ui.arena, key) catch |err| t.ui.fail(err);
        return node;
    }

    pub fn endRow(t: *Table) void {
        t.ui.end();
    }

    fn isCurrent(t: *const Table, column: usize) bool {
        return !t.s.head and t.s.row == t.at.row and t.s.column == column;
    }

    fn dress(t: *Table, node: *Node, column: usize) void {
        node.look = &t.looks[column];
        node.extra = &t.extras[column];
        if (!t.isCurrent(column)) return;
        t.active = node;
        t.mark(node);
    }

    /// Show the keyboard focus on this part of the table.
    fn mark(t: *Table, node: *Node) void {
        if (t.ui.focused(t.node) and t.ui.host.viewer.core.modality == .keyboard) node.props.states = states(.{ .@"focus-visible" = true });
    }

    /// What is before the first cell of a row in an outline. Returns its width.
    fn lead(t: *Table, column: usize) f32 {
        const all = t.o.outline orelse return 0;
        if (column != t.order[0]) return 0;
        const ui = t.ui;
        const o = all[t.at.row];
        const width: f32 = if (ui.style.get(.table_branch).width) |v| (if (v == .number) v.number else 20) else 20;
        // Deep rows keep some room for what they say.
        const indent = @min(width * @as(f32, @floatFromInt(o.level)), @round(t.widths[column] / 2)) + if (o.branch) 0 else width;
        if (indent > 0) ui.look(ui.add(null, .box, .{ .height = .{ .number = 1 } })).width = .{ .number = indent };
        if (!o.branch) return indent;
        const button = ui.add("branch", .image, .{ .role = .button, .interactive = .clickable, .tab_index = -1, .flags = .{ .preserve_focus = true } });
        button.props.picture = .{ .icon = if (o.open) .chevron_down else .chevron_right };
        button.props.name = if (o.open) "Close" else "Open";
        button.props.states = states(.{ .expanded = o.open });
        ui.dress(button, .table_branch);
        // Easier to hit.
        ui.look(button).height = .{ .number = t.s.window.pitch };
        if (ui.clicked(button)) t.clicked_branch = t.at.row;
        return indent + width;
    }

    fn flip(t: *Table, index: usize) void {
        const all = t.o.outline.?;
        const o = all[index];
        t.did.branch = .{ .row = index, .open = !o.open };
        t.s.flipped = .{ .row = index, .count = all.len };
        t.ui.refresh();
        // The current row must not disappear.
        if (o.open and t.s.row > index and t.s.row < all.len) {
            for (all[index + 1 .. t.s.row + 1]) |inside| {
                if (inside.level <= o.level) return;
            }
            t.move(index, false, false);
        }
    }

    /// Left and Right in the first column. Returns whether it was one of them.
    fn unfold(t: *Table) bool {
        const all = t.o.outline orelse return false;
        const s = t.s;
        if (s.head or s.column != t.order[0] or s.row >= all.len) return false;
        const o = all[s.row];
        if (o.branch and t.ui.pressed(t.node, if (o.open) "ArrowLeft" else "ArrowRight")) {
            t.flip(s.row);
            return true;
        }
        if (o.level == 0 or !t.ui.pressed(t.node, "ArrowLeft")) return false;
        var i = s.row;
        while (i > 0) {
            i -= 1;
            if (all[i].level >= o.level) continue;
            t.move(i, false, false);
            return true;
        }
        return false;
    }

    /// A cell with a line of text.
    pub fn text(t: *Table, column: usize, content: []const u8) void {
        if (t.o.outline != null and column == t.order[0]) {
            const node = t.ui.begin(column, .box, .{ .role = .gridcell });
            defer t.ui.end();
            node.props.name = content;
            t.dress(node, column);
            const before = t.lead(column);
            const line = t.ui.add(null, .text, .{});
            line.props.content = content;
            line.look = &t.words;
            if (t.s.fitting & bit(column) != 0) t.widest[column] = @max(t.widest[column], t.ui.measure(content, null) + before + 2 * PAD);
            return;
        }
        const key: ?usize = if (t.isCurrent(column)) column else null;
        const node = if (key) |k| t.ui.add(k, .text, .{ .role = .gridcell }) else t.ui.add(null, .text, .{ .role = .gridcell });
        node.props.content = content;
        t.dress(node, column);
        if (t.s.fitting & bit(column) != 0) t.widest[column] = @max(t.widest[column], t.ui.measure(content, null) + 2 * PAD);
    }

    /// Open a cell to put anything in, such as a checkbox. Enter goes to the
    /// first control in it, and Escape back.
    pub fn cell(t: *Table, column: usize) *Node {
        const node = t.ui.begin(column, .box, .{ .role = .gridcell });
        t.dress(node, column);
        if (t.s.edit) |e| if (e.key == t.at.key and e.column == column) {
            t.editor = node;
        };
        _ = t.lead(column);
        return node;
    }

    pub fn endCell(t: *Table) void {
        t.ui.end();
    }

    /// Whether the user is changing this cell, which Enter, F2 or a double
    /// click starts. Asking makes it a cell that can be changed. If so, build
    /// a control in it instead of text. It is over when the focus leaves.
    ///
    ///     if (t.editing(c)) {
    ///         _ = t.cell(c);
    ///         defer t.endCell();
    ///         if (widgets.select(ui, "unit", .{ ... })) |i| row.unit = i;
    ///     } else t.text(c, row.unit);
    pub fn editing(t: *Table, column: usize) bool {
        if (t.isCurrent(column)) t.editable = true;
        const e = t.s.edit orelse return false;
        if (e.key != t.at.key or e.column != column) return false;
        // The app may have moved the row.
        t.s.edit.?.row = t.at.row;
        if (t.s.phase != .commit) t.s.row = t.at.row;
        return true;
    }

    /// Text that can be changed. Returns the new text once the user is done.
    /// Enter and leaving the cell keep it, and Escape does not.
    pub fn edit(t: *Table, column: usize, value: []const u8) ?[]const u8 {
        return t.change(column, value, null);
    }

    /// The same for a number. The user cannot go on with Enter while the text
    /// is not a number that fits, and leaving the cell brings back the old one.
    pub fn number(t: *Table, column: usize, o: widgets.Number) ?f64 {
        var buffer: [64]u8 = undefined;
        const shown = t.ui.arena.dupe(u8, o.write(&buffer, o.value)) catch "";
        const now = t.change(column, shown, o) orelse return null;
        const v = switch (o.read(t.ui.arena, now)) {
            .value => |v| v,
            .problem => return null,
        };
        return if (v != o.value) v else null;
    }

    fn change(t: *Table, column: usize, value: []const u8, as: ?widgets.Number) ?[]const u8 {
        const ui = t.ui;
        const s = t.s;
        if (value.len > MAX_TEXT or !t.editing(column)) {
            t.text(column, value);
            return null;
        }
        if (s.phase == .start and !s.typed) {
            @memcpy(s.draft[0..value.len], value);
            s.len = value.len;
        }
        _ = t.cell(column);
        const input = widgets.fieldNode(ui, "edit", .{ .name = t.o.columns[column].title, .value = ui.arena.dupe(u8, s.draft[0..s.len]) catch "", .input_mode = if (as) |n| (if (n.format) |f| f.input_mode else .decimal) else null });
        const look = ui.look(input);
        look.flex = 1;
        look.min_height = null;
        look.padding = .{ .axis = .{ 2, PAD - 1 } };
        look.text_align = if (t.o.columns[column].end) .right else null;
        if (ui.edited(input)) |now| if (now.len <= MAX_TEXT) {
            @memcpy(s.draft[0..now.len], now);
            s.len = now.len;
        };
        const draft = s.draft[0..s.len];
        const problem: ?[]const u8 = if (as) |n| switch (n.read(ui.arena, draft)) {
            .value => null,
            .problem => |p| p,
        } else null;
        if (problem) |p| {
            input.props.states = states(.{ .invalid = true });
            input.props.description = p;
            widgets.note(ui, input, p);
        }
        t.endCell();

        const yes = ui.submitted(input);
        const escape = ui.pressed(input, "Escape");
        if (yes and problem != null) return null;
        const left = s.phase == .commit or (s.phase == .on and !ui.focused(input));
        if (!yes and !escape and !left) return null;
        if (yes or escape) ui.focus(t.node);
        s.edit = null;
        ui.refresh();
        if (escape or problem != null or std.mem.eql(u8, draft, value)) return null;
        return ui.arena.dupe(u8, draft) catch null;
    }

    // ── What the user did ─────────────────────────────────────────────

    /// Close the table. Call this once, after its rows.
    pub fn done(t: *Table) Done {
        const ui = t.ui;
        const s = t.s;
        const w = &s.window;
        ui.end();
        if (t.order.len == 0) return .{};
        if (t.o.menu.len > 0 and t.o.count > 0) t.did.command = t.menu();
        ui.end();
        t.fit();
        if (s.edit != null) t.follow();

        for (t.body.children.items, t.first..) |child, i| if (ui.clicked(child)) {
            t.click(i);
            break;
        };
        if (t.clicked_branch) |i| {
            ui.focus(t.node);
            if (s.edit != null) s.phase = .commit;
            t.flip(i);
        }
        if (ui.focused(t.node)) t.keys(t.node) else if (t.searching()) |field| {
            if (ui.submitted(field)) t.enter(false) else t.keys(field);
        } else if (ui.holdsFocus(t.node) and ui.pressed(t.node, "Escape")) {
            s.edit = null;
            ui.focus(t.node);
        }

        const before = .{ w.offset, s.x };
        _ = ui.scrolled(t.body, &w.offset, w.limit());
        const across = @max(0, t.total - t.view[0]);
        _ = ui.scrolledAcross(t.body, &s.x, across);
        s.x = std.math.clamp(s.x, 0, across);
        // Something half typed must not scroll away, or it would be lost.
        if (s.show or s.edit != null) {
            if (!s.head) w.reveal(std.math.lossyCast(u32, if (s.edit != null and s.phase != .commit) s.edit.?.row else s.row));
            const from = t.starts[s.column];
            const to = from + t.widths[s.column];
            s.x = std.math.clamp(s.x, @min(from, @max(0, to - t.view[0])), from);
            s.show = false;
        }
        if (t.o.place) |p| if (before[0] != w.offset) {
            p.* = if (t.o.follow and w.offset >= w.limit() - 1) null else w.offset;
        };
        if (before[0] != w.offset or before[1] != s.x) ui.refresh();
        if (t.active) |a| if (t.view[1] > 0) {
            ui.extra(t.node).collection.?.active = a.id;
            if (t.o.search) |field| ui.extra(field).collection = .{ .active = a.id, .controls = t.node.id };
        };
        return t.did;
    }

    fn menu(t: *Table) ?usize {
        const ui = t.ui;
        const s = t.s;
        if (ui.input.menu) |*asked| if (std.mem.indexOfScalar(u32, asked.path, t.node.id) != null) {
            const on: ?usize = for (t.body.children.items, t.first..) |child, i| {
                if (std.mem.indexOfScalar(u32, asked.path, child.id) != null) break i;
            } else null;
            if (s.edit != null) {
                // It is about the text in the cell, not the row.
                ui.input.menu = null;
            } else if (on) |i| {
                s.row = i;
                s.head = false;
                t.under();
                ui.focus(t.node);
                if (!interaction.hasState(t.body.children.items[i - t.first], "selected")) t.move(i, false, false);
            } else if (ui.focused(t.node) and !s.head) {
                const spot = if (t.active) |a| ui.host.frame.?.bounds(a.id) else null;
                if (spot) |r| asked.at = .{ r.x, r.y + r.height };
            } else ui.input.menu = null;
        };
        return widgets.contextMenu(ui, t.node, t.o.name, t.o.menu);
    }

    /// Make the column under the pointer the current one.
    fn under(t: *Table) void {
        const p = t.ui.pointerIn(t.body) orelse return;
        const x = p[0] + @as(f32, @floatCast(t.s.x));
        for (t.order) |c| if (x >= t.starts[c]) {
            t.s.column = c;
        };
    }

    /// Bring the focus into the cell that is being changed, and see when it leaves.
    fn follow(t: *Table) void {
        const ui = t.ui;
        const s = t.s;
        const box = t.editor orelse {
            // The row is gone, or now has something else in this cell.
            if (!ui.used) s.edit = null;
            return;
        };
        if (s.phase == .start) {
            const c = control(box) orelse {
                s.edit = null;
                return;
            };
            if (s.typed) ui.focusEnd(c) else ui.focus(c);
            s.phase = .waiting;
        } else if (s.phase != .commit and holds(box, ui.host.viewer.core.focus_node)) {
            s.phase = .on;
        } else if (s.phase != .waiting or ui.host.focus_after == null) {
            // A menu that just closed gives the focus back after this.
            if (s.phase == .on) if (ui.host.viewer.core.focus_node) |id| if (!ui.index.contains(id)) return;
            s.edit = null;
            ui.refresh();
        }
    }

    fn click(t: *Table, index: usize) void {
        const ui = t.ui;
        const s = t.s;
        t.under();
        const held = ui.modifiers();
        const twice = ui.clicks() == 2;
        const same = s.row == index and !s.head;
        s.head = false;
        ui.focus(t.node);
        if (s.edit != null) s.phase = .commit;
        ui.refresh();
        if (twice and same) return t.enter(false);
        t.move(index, held & Mod.shift != 0, held & (Mod.control | Mod.meta) != 0);
    }

    /// Make a row the current one, and select it.
    fn move(t: *Table, index: usize, extend: bool, toggle: bool) void {
        const s = t.s;
        s.row = index;
        s.show = true;
        t.ui.refresh();
        if (t.o.multiple and extend) {
            s.anchor = @min(s.anchor, t.o.count - 1);
            t.did.pick = .{ .first = @min(s.anchor, index), .last = @max(s.anchor, index), .at = index };
            return;
        }
        s.anchor = index;
        t.did.pick = .{ .first = index, .last = index, .at = index, .toggle = t.o.multiple and toggle };
    }

    fn searching(t: *const Table) ?*Node {
        const field = t.o.search orelse return null;
        return if (t.ui.focused(field)) field else null;
    }

    fn keys(t: *Table, n: *const Node) void {
        const ui = t.ui;
        const s = t.s;
        const held = ui.modifiers();
        const ctrl = held & (Mod.control | Mod.meta) != 0;
        const shift = held & Mod.shift != 0;
        const count = t.o.count;
        const place = std.mem.indexOfScalar(usize, t.order, s.column) orelse 0;

        if (n == t.node and t.unfold()) return;
        var to = place;
        if (ui.pressed(n, "ArrowLeft")) {
            if (s.head and shift) return t.resize(s.column, t.widths[s.column] - 8);
            to = place -| 1;
        } else if (ui.pressed(n, "ArrowRight")) {
            if (s.head and shift) return t.resize(s.column, t.widths[s.column] + 8);
            to = place + 1;
        } else if (!ctrl and ui.pressed(n, "Home")) {
            to = 0;
        } else if (!ctrl and ui.pressed(n, "End")) to = t.order.len;
        to = @min(to, t.order.len - 1);
        if (to != place) {
            s.column = t.order[to];
            s.show = true;
            return ui.refresh();
        }

        if (ui.pressed(n, "ArrowUp")) {
            if (s.row == 0 or count == 0) {
                if (n != t.node) return;
                s.head = true;
                s.show = true;
                return ui.refresh();
            }
            if (!s.head) return t.move(s.row - 1, shift, false);
        }
        if (count > 0) {
            const page = @max(1, @as(usize, @intFromFloat(t.view[1] / s.window.pitch)) -| 1);
            const next: ?usize = if (ui.pressed(n, "ArrowDown"))
                (if (s.head) 0 else @min(s.row + 1, count - 1))
            else if (ui.pressed(n, "PageDown"))
                @min(s.row + page, count - 1)
            else if (ui.pressed(n, "PageUp"))
                s.row -| page
            else if (ui.pressed(n, "Home"))
                0
            else if (ui.pressed(n, "End"))
                count - 1
            else
                null;
            if (next) |i| {
                s.head = false;
                return t.move(i, shift, false);
            }
            if (t.o.multiple and ctrl and ui.pressed(n, "a")) {
                t.did.pick = .{ .first = 0, .last = count - 1, .at = s.row };
                return ui.refresh();
            }
        }
        if (n != t.node) return;
        if (ui.pressed(n, "Enter") or ui.pressed(n, "F2")) return if (s.head) t.sortBy(s.column) else t.enter(false);
        if (ui.pressed(n, " ")) return if (s.head) t.sortBy(s.column) else if (count > 0) t.move(s.row, shift, true);
        if (s.head or !t.editable) return;
        // Typing replaces what is in the cell, as in a spreadsheet.
        if (ui.typed(n)) |c| {
            @memcpy(s.draft[0..c.len], c);
            s.len = c.len;
            t.enter(true);
        }
    }

    /// Go into the current cell.
    fn enter(t: *Table, typed: bool) void {
        const s = t.s;
        if (t.o.count == 0) return;
        const key = t.keyOf(s.row) orelse return;
        if (t.editable) {
            s.edit = .{ .row = s.row, .key = key, .column = s.column };
            s.phase = .start;
            s.typed = typed;
            return t.ui.refresh();
        }
        if (t.active) |a| if (control(a)) |c| return t.ui.focus(c);
        t.did.open = s.row;
        t.ui.refresh();
    }

    fn keyOf(t: *const Table, index: usize) ?u64 {
        return if (index >= t.first and index - t.first < t.row_keys.items.len) t.row_keys.items[index - t.first] else null;
    }

    // ── Columns ───────────────────────────────────────────────────────

    fn sortBy(t: *Table, column: usize) void {
        if (!t.o.columns[column].sorts) return;
        const again = if (t.o.sort) |s| s.column == column and !s.down else false;
        t.did.sort = .{ .column = column, .down = again };
        t.ui.refresh();
    }

    fn resize(t: *Table, column: usize, width: f32) void {
        const to = std.math.clamp(@round(width), t.o.columns[column].min, 4000);
        t.s.widths[column] = to;
        t.did.resized = .{ .column = column, .width = to };
        t.ui.refresh();
    }

    /// Settle the columns that wait for the width of their text.
    fn fit(t: *Table) void {
        if (t.end == t.first) return;
        var settled = false;
        for (t.order) |c| if (t.s.fitting & bit(c) != 0) {
            t.s.fitting &= ~bit(c);
            t.s.widths[c] = std.math.clamp(t.widest[c], t.o.columns[c].min, WIDEST);
            settled = true;
        };
        if (settled) t.ui.refresh();
    }

    fn header(t: *Table) void {
        const ui = t.ui;
        const s = t.s;
        // A scroll area only to cut it off. It moves with the rows.
        const clip = ui.begin("header", .scroll, .{});
        ui.dress(clip, .table_header);
        t.clip = clip;
        ui.look(clip).height = .{ .number = t.o.row_height + 1 };
        clip.props.scroll_left = @floatCast(s.x - t.starts[t.shown[0]]);
        ui.extra(clip).extent = .{ .width = 1, .height = 1 };
        const line = ui.begin(null, .box, .{ .direction = .row, .role = .row });
        ui.look(line).width = .{ .number = t.total };
        ui.look(line).height = .{ .number = t.o.row_height };
        ui.extra(line).collection = .{ .row = 1 };
        for (t.shown) |c| {
            const column = t.o.columns[c];
            const node = ui.begin(c, .box, .{ .role = .columnheader, .tab_index = -1, .interactive = .clickable, .flags = .{ .preserve_focus = true } });
            ui.dress(node, .table_title);
            const look = ui.look(node);
            look.width = .{ .number = t.widths[c] };
            look.height = .{ .number = t.o.row_height };
            look.padding = .{ .sides = .{ 0, 0, 0, PAD } };
            if (!column.sorts) look.cursor = .default;
            node.props.name = column.title;
            const by: ?Sort = if (t.o.sort) |o| (if (o.column == c) o else null) else null;
            ui.extra(node).collection = .{ .column = t.position(c), .sort = if (by) |b| (if (b.down) .descending else .ascending) else null };
            if (s.head and s.column == c) {
                t.active = node;
                t.mark(node);
            }
            if (column.end) if (by) |b| arrow(ui, b.down, .{ 0, 6, 0, 0 });
            const title = ui.add(null, .text, .{});
            title.props.content = column.title;
            ui.dress(title, .table_heading);
            if (column.end) ui.look(title).text_align = .right;
            if (!column.end) if (by) |b| arrow(ui, b.down, .{ 0, 4, 0, 6 });
            // Pressing it is not a click on the title.
            const grip = ui.begin("grip", .box, .{ .width = .{ .number = GRIP }, .direction = .row, .@"align" = .center, .justify = .end, .role = .separator, .interactive = .focusable, .tab_index = -1, .cursor = .ew_resize, .flags = .{ .preserve_focus = true } });
            grip.props.name = std.fmt.allocPrint(ui.arena, "Width of {s}", .{column.title}) catch "Width";
            ui.look(grip).height = .{ .number = t.o.row_height };
            grip.props.value = std.fmt.allocPrint(ui.arena, "{d:.0}", .{t.widths[c]}) catch "";
            ui.dress(ui.add(null, .box, .{}), .table_line);
            ui.end();
            ui.end();
            if (ui.dragged(grip)) |by_| {
                if (by_[0] == 0 and by_[1] == 0) s.grabbed = t.widths[c];
                if (ui.clicks() == 2) {
                    s.fitting |= bit(c);
                    ui.refresh();
                } else if (by_[0] != 0) t.resize(c, s.grabbed + by_[0]);
            }
            if (ui.clicked(node)) {
                s.head = true;
                s.column = c;
                ui.focus(t.node);
                if (s.edit != null) s.phase = .commit;
                t.sortBy(c);
            }
        }
        ui.end();
        ui.end();
    }

    /// Counts from one, without hidden columns.
    fn position(t: *const Table, column: usize) u32 {
        return @intCast((std.mem.indexOfScalar(usize, t.order, column) orelse 0) + 1);
    }
};

fn bit(column: usize) u64 {
    return @as(u64, 1) << @intCast(column);
}

fn arrow(ui: *Ui, down: bool, comptime around: [4]f32) void {
    _ = ui.begin(null, .box, .{ .padding = .{ .sides = around } });
    defer ui.end();
    var path = ui.outline();
    if (down) path.polygon(&.{ .{ 0, 0 }, .{ 8, 0 }, .{ 4, 5 } }) else path.polygon(&.{ .{ 0, 5 }, .{ 8, 5 }, .{ 4, 0 } });
    const node = ui.add(null, .box, .{});
    ui.shape(node, &path, .{ 8, 5 });
    ui.dress(node, .table_arrow);
}

fn holds(node: *const Node, id: ?u32) bool {
    if (node.id == id) return true;
    for (node.children.items) |child| if (holds(child, id)) return true;
    return false;
}

/// The first thing in a cell that can have the focus from the keyboard.
fn control(node: *const Node) ?*const Node {
    for (node.children.items) |child| {
        if (interaction.focusable(child) and (child.props.tab_index orelse 0) >= 0) return child;
        if (control(child)) |c| return c;
    }
    return null;
}

/// Open a table. It fills the space left over in a column, unless you put it
/// in an element with a height. See the top of this file.
pub fn begin(ui: *Ui, key: anytype, o: Options) *Table {
    const node = ui.begin(key, .box, .{ .direction = .column, .flex = 1, .role = .grid, .interactive = .focusable });
    node.props.name = o.name;
    const s = ui.state("table", State, .{});
    const t = ui.arena.create(Table) catch @panic("out of memory");
    t.* = .{ .ui = ui, .node = node, .first = 0, .end = 0, .shown = &.{}, .o = o, .s = s, .body = node, .clip = node, .order = &.{}, .widths = &.{}, .starts = &.{}, .total = 0 };
    build(t) catch |err| ui.fail(err);
    return t;
}

fn build(t: *Table) !void {
    const ui = t.ui;
    const s = t.s;
    const a = ui.arena;
    const o = t.o;
    const n = o.columns.len;
    if (n == 0 or n > max_columns) return error.WrongColumnCount;
    if (o.outline) |all| if (all.len != o.count) return error.WrongOutline;

    // The rows' own size, from the last layout. It never depends on them.
    const size = ui.size(t.node);
    t.view = .{ size[0], @max(0, size[1] - o.row_height - 1) };

    var order: std.ArrayList(usize) = try .initCapacity(a, n);
    for (o.columns, 0..) |c, i| if (!c.hidden) order.appendAssumeCapacity(i);
    if (order.items.len == 0) return error.WrongColumnCount;
    t.order = order.items;
    if (s.column >= n or o.columns[s.column].hidden) s.column = t.order[0];

    // Fixed columns first. Those that share get what is left, but never less
    // than their least width: then the table scrolls sideways.
    t.widest = try a.alloc(f32, n);
    const widths = try a.alloc(f32, n);
    const starts = try a.alloc(f32, n);
    @memset(widths, 0);
    @memset(starts, 0);
    var used: f32 = 0;
    var shares: f32 = 0;
    for (t.order) |i| {
        const c = o.columns[i];
        t.widest[i] = ui.measure(c.title, .semibold) + PAD + 6 + 14 + GRIP;
        if (s.widths[i] == 0) switch (c.width) {
            .fixed => |w| {
                s.widths[i] = w;
                s.fitting &= ~bit(i);
            },
            .flex => s.fitting &= ~bit(i),
            .fit => {},
        };
        if (s.widths[i] == 0) switch (c.width) {
            .flex => |f| shares += f,
            else => widths[i] = @max(c.min, t.widest[i]),
        } else widths[i] = s.widths[i];
        used += widths[i];
    }
    var left = @max(0, t.view[0] - BAR - used);
    // One that cannot have its share leaves less for the others.
    var again = true;
    while (again) {
        again = false;
        for (t.order) |i| if (widths[i] == 0) {
            const share = o.columns[i].width.flex;
            if (left * share / shares >= o.columns[i].min) continue;
            widths[i] = o.columns[i].min;
            left = @max(0, left - widths[i]);
            shares -= share;
            again = true;
        };
    }
    for (t.order) |i| if (widths[i] == 0) {
        widths[i] = @floor(left * o.columns[i].width.flex / shares);
    };
    for (t.order) |i| {
        starts[i] = t.total;
        t.total += widths[i];
    }
    t.widths = widths;
    t.starts = starts;
    s.x = std.math.clamp(s.x, 0, @max(0, t.total - t.view[0]));

    // Leave out columns that are out of sight, except to measure their text.
    var from: usize = 0;
    var to: usize = t.order.len;
    var measuring = false;
    for (t.order) |i| measuring = measuring or s.fitting & bit(i) != 0;
    if (t.view[0] > 0 and !measuring) {
        const x: f32 = @floatCast(s.x);
        const ahead = ui.ahead(s.body, .across);
        while (from + 1 < to and starts[t.order[from + 1]] <= x - ahead[0]) from += 1;
        while (to > from + 1 and starts[t.order[to - 1]] >= x + t.view[0] + ahead[1]) to -= 1;
    }
    t.shown = t.order[from..to];

    // The current row. It stays the same one if others appear above it.
    if (s.flipped) |f| {
        for ([_]*usize{ &s.row, &s.anchor }) |at| if (at.* > f.row) {
            at.* = @max(f.row, (at.* + o.count) -| f.count);
        };
        s.flipped = null;
    }
    if (o.current != null and o.current != s.given and (s.row != o.current.? or s.head)) {
        s.anchor = o.current.?;
        s.row = o.current.?;
        s.head = false;
        s.show = true;
    }
    s.given = o.current;
    s.row = @min(s.row, o.count -| 1);

    ui.extra(t.node).collection = .{ .rows = std.math.lossyCast(u32, o.count + 1), .columns = @intCast(t.order.len), .branch = o.outline != null };
    t.header();

    const body = ui.begin("rows", .scroll, .{ .flex = 1, .role = .rowgroup });
    t.body = body;
    s.body = body.id;
    ui.extra(t.clip).scroll_left_with = body.id;
    t.foot = if (t.view[0] > 0 and t.total > t.view[0]) BAR else 0;
    const kept = if (o.place) |p| p.* else null;
    if (s.window.height == 0) if (kept) |at| {
        s.window.offset = at;
    };
    const last = o.follow and (if (s.window.height == 0) kept == null else s.window.offset >= s.window.limit() - 1);
    s.window.configure(std.math.lossyCast(u32, o.count), o.row_height, @max(0, t.view[1] - t.foot));
    if (s.show and !s.head) s.window.reveal(std.math.lossyCast(u32, s.row));
    if (last) s.window.scroll(s.window.limit());
    const part = s.window.visible(1, ui.ahead(body.id, .down));
    t.first = part.first;
    t.end = part.end;
    body.props.scroll_top = part.scroll_top;
    body.props.scroll_left = @floatCast(s.x - starts[t.shown[0]]);
    ui.extra(body).extent = .{ .width = t.total, .height = s.window.pitch * @as(f32, @floatFromInt(o.count)) + t.foot, .x = starts[t.shown[0]], .y = @floatCast(s.window.y(part.first)) };

    const row_look = try a.create(types.Look);
    row_look.* = ui.style.get(.table_row).*;
    row_look.gap = 2 * PAD;
    row_look.padding = .{ .sides = .{ 0, PAD, 0, PAD } };
    row_look.width = .{ .number = t.total };
    row_look.height = .{ .number = s.window.pitch };
    t.row_look = row_look;
    t.looks = try a.alloc(types.Look, n);
    t.extras = try a.alloc(types.Extra, n);
    t.words = ui.style.get(.table_cell).*;
    t.words.flex = 1;
    for (t.shown) |i| {
        const look = &t.looks[i];
        look.* = ui.style.get(.table_cell).*;
        look.width = .{ .number = widths[i] - 2 * PAD };
        if (o.columns[i].end) {
            look.text_align = .right;
            look.justify = .end;
        }
        t.extras[i] = .{ .collection = .{ .column = t.position(i) } };
    }
    if (o.count == 0 and o.empty.len > 0) {
        const note = ui.add(null, .text, .{});
        note.props.content = o.empty;
        ui.dress(note, .table_empty);
    }
}
