//! Shows data that the app knows nothing about: a table to sort and filter, or
//! a tree to open. Built only from the public parts of `Ui`.
//!
//!     var view: present.State = .init(gpa);   // kept by the app
//!     present.show(ui, "result", &data, &view, .{ .name = "Files", .height = 300 });
const std = @import("std");
const types = @import("../core/types.zig");
const slots = @import("../core/slots.zig");
const data = @import("../core/data.zig");
const design = @import("design.zig");
const table = @import("table.zig");
const widgets = @import("widgets.zig");
const Ui = @import("ui.zig").Ui;
const Node = @import("ui.zig").Node;
const Allocator = std.mem.Allocator;
const Token = slots.TokenSlot;

/// Tables with more rows than this can be filtered.
const FEW = 8;
/// Trees open by themselves until they have about so many lines.
const OPEN = 24;
const BAR = 80;
const TOOLS = 36;

/// What the user did with it. It has to outlive the view, so that a view that
/// was out of sight comes back as it was.
pub const State = struct {
    gpa: Allocator,
    order: ?[]u32 = null,
    sort: ?data.Sort = null,
    query: std.ArrayList(u8) = .empty,
    /// How far the table is scrolled.
    place: ?f64 = null,
    chosen: ?u32 = null,
    /// How high its own layout is for a row, if it brought one that works.
    own: ?f32 = null,
    /// The user wants to see the plain table instead.
    plain: bool = false,
    top: f64 = 0,
    /// Of a tree.
    lines: std.ArrayList(Line) = .empty,
    open: std.AutoHashMapUnmanaged(u64, void) = .empty,
    begun: bool = false,

    pub fn init(gpa: Allocator) State {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *State) void {
        if (s.order) |o| s.gpa.free(o);
        s.query.deinit(s.gpa);
        s.lines.deinit(s.gpa);
        s.open.deinit(s.gpa);
    }

    /// Rows were added at the end, and so many at the start are gone.
    pub fn moved(s: *State, gone: usize) void {
        if (s.chosen) |at| s.chosen = if (at >= gone) at - @as(u32, @intCast(gone)) else null;
        s.reorder();
    }

    /// It is all new. What the user did stays where it still means something.
    pub fn replaced(s: *State, old: *const data.Data, new: *const data.Data) !void {
        // The same row is the one that begins with the same value.
        if (s.chosen) |at| s.chosen = if (at >= old.rows.len or old.tree != null) null else for (new.rows, 0..) |row, i| {
            if (row.len > 0 and data.before(row[0], old.rows[at][0]) == .eq) break @as(u32, @intCast(i));
        } else null;
        if (s.sort) |by| s.sort = if (new.field(old.fields[by.field].name)) |i| .{ .field = i, .down = by.down } else null;
        s.reorder();
        s.own = null;
        try s.layout(new);
        if (new.tree) |v| try s.unfold(v) else s.lines.clearRetainingCapacity();
    }

    fn reorder(s: *State) void {
        if (s.order) |o| s.gpa.free(o);
        s.order = null;
    }

    fn start(s: *State, d: *const data.Data) !void {
        if (s.begun) return;
        s.begun = true;
        s.sort = d.sort;
        try s.layout(d);
        if (d.tree) |v| {
            // Level by level, so that one long part does not hide the others.
            try s.unfold(v);
            var depth: u16 = 0;
            while (depth < 4) : (depth += 1) {
                var more: usize = 0;
                for (s.lines.items) |l| if (l.level == depth) {
                    more += count(l.value);
                };
                if (more == 0 or s.lines.items.len + more > OPEN) break;
                for (s.lines.items) |l| if (l.level == depth and l.value.branch()) try s.open.put(s.gpa, l.id, {});
                try s.unfold(v);
            }
        }
    }

    fn layout(s: *State, d: *const data.Data) !void {
        if (d.view) |v| if (d.tree == null) {
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            defer arena.deinit();
            if (design.decode(arena.allocator(), v)) |own| {
                s.own = own.height;
            } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        };
    }

    /// Make the lines of a tree again.
    fn unfold(s: *State, v: data.Value) !void {
        s.lines.clearRetainingCapacity();
        if (v.branch()) try s.inside(v, 0, 0) else try s.lines.append(s.gpa, .{ .id = 1, .level = 0, .name = .{ .text = "" }, .value = v });
    }

    fn inside(s: *State, v: data.Value, level: u16, parent: u64) Allocator.Error!void {
        const n = count(v);
        for (0..n) |i| {
            const id = std.hash.int(parent ^ (i + 1)) | 1;
            const name: Line.Name, const value = switch (v) {
                .record => |all| .{ .{ .text = all[i].name }, all[i].value },
                .list => |all| .{ .{ .index = i }, all[i] },
                else => unreachable,
            };
            try s.lines.append(s.gpa, .{ .id = id, .level = level, .name = name, .value = value });
            if (s.open.contains(id)) try s.inside(value, level + 1, id);
        }
    }
};

const Line = struct {
    id: u64,
    level: u16,
    name: Name,
    value: data.Value,

    const Name = union(enum) { text: []const u8, index: usize };
};

fn count(v: data.Value) usize {
    return switch (v) {
        .record => |all| all.len,
        .list => |all| all.len,
        else => 0,
    };
}

pub const Options = struct {
    name: []const u8 = "Data",
    /// All that it may take. It is less if it needs less.
    height: f32 = 320,
    row_height: f32 = 26,
    /// Rows that there are, but not here.
    missing: u64 = 0,
    /// Rows are added at the end.
    follow: bool = false,
};

/// How high it would like to be.
pub fn height(d: *const data.Data, s: *State, o: Options) f32 {
    s.start(d) catch return o.height;
    const rows: f32 = @floatFromInt(if (d.tree != null) s.lines.items.len else d.rows.len);
    if (s.own) |each| if (!s.plain) return @min(o.height, rows * each + if (tools(d, o)) TOOLS else @as(f32, 0));
    // The header, the rows, and a border above and below.
    return @min(o.height, (rows + 1) * o.row_height + 3 + if (tools(d, o)) TOOLS else @as(f32, 0));
}

fn tools(d: *const data.Data, o: Options) bool {
    return d.tree == null and (d.rows.len > FEW or o.missing > 0);
}

pub fn show(ui: *Ui, key: anytype, d: *const data.Data, s: *State, o: Options) void {
    build(ui, key, d, s, o) catch |err| ui.fail(err);
}

fn build(ui: *Ui, key: anytype, d: *const data.Data, s: *State, o: Options) !void {
    try s.start(d);
    const box = ui.begin(key, .box, .{ .role = .group, .direction = .column, .background = .token(Token.surface) });
    defer ui.end();
    box.props.name = o.name;
    ui.look(box).height = .{ .number = height(d, s, o) };
    if (d.tree != null) return tree(ui, d, s, o);

    const a = ui.arena;
    var field: ?*Node = null;
    if (tools(d, o)) {
        const row = widgets.row(ui, 8);
        defer ui.end();
        ui.look(row).@"align" = .center;
        ui.look(row).height = .{ .number = TOOLS };
        ui.look(row).padding = .{ .axis = .{ 0, 8 } };
        const text = widgets.fieldNode(ui, "filter", .{ .name = "Filter", .value = s.query.items, .placeholder = "Filter" });
        ui.look(text).width = .{ .number = 200 };
        ui.look(text).min_height = 26;
        ui.look(text).padding = .{ .axis = .{ 2, 8 } };
        field = text;
        // The count is beside it.
        ui.look(row).padding = .{ .sides = .{ 0, 190, 0, 8 } };
        if (o.name.len > 0) ui.add("name", .text, .{ .flex = 1, .color = .token(Token.text_secondary), .text_overflow = .ellipsis }).props.content = o.name;
        const typed: ?[]const u8 = if (ui.edited(text)) |now| now else if (s.query.items.len > 0 and ui.pressed(text, "Escape")) "" else null;
        if (typed) |now| {
            const own = try a.dupe(u8, now);
            s.query.clearRetainingCapacity();
            try s.query.appendSlice(s.gpa, own);
            s.reorder();
            ui.refresh();
        }
    }
    if (s.order == null) s.order = try data.order(s.gpa, d, s.sort, s.query.items);
    const order = s.order.?;
    if (field != null) {
        // Beside the field, but only known now.
        const said = try if (order.len < d.rows.len) std.fmt.allocPrint(a, "{d} of {d} rows", .{ order.len, d.rows.len }) else if (o.missing > 0) std.fmt.allocPrint(a, "The first {d} of {d} rows", .{ d.rows.len, d.rows.len + o.missing }) else std.fmt.allocPrint(a, "{d} rows", .{d.rows.len});
        const note = ui.add("count", .text, .{ .role = .status, .color = .token(Token.text_secondary), .place = .{ .side = .over, .@"align" = .end, .gap = 10 } });
        note.props.content = said;
    }

    if (s.own != null and !s.plain) return cards(ui, box, d, s, order);
    const columns = try a.alloc(table.Column, d.fields.len);
    for (columns, d.fields) |*c, *f| c.* = .{ .title = try data.clean(a, f.heading()), .end = f.end() and f.show != .bar, .hidden = f.hidden, .min = if (f.show == .bar) BAR + 60 else 40 };
    const MENU = [_]widgets.Item{ .{ .label = "Copy row" }, .{ .label = "Copy as JSON" }, .{ .label = "Copy all rows", .apart = true }, .{ .label = "Show its own layout", .apart = true } };
    const t = table.begin(ui, "rows", .{
        .name = o.name,
        .columns = columns,
        .count = order.len,
        .row_height = o.row_height,
        .sort = if (s.sort) |by| .{ .column = by.field, .down = by.down } else null,
        .empty = if (d.rows.len == 0) "No rows" else "No row has this",
        .menu = if (s.own != null) &MENU else MENU[0..3],
        .search = field,
        .follow = o.follow and s.sort == null,
        .place = &s.place,
    });
    for (t.first..t.end) |i| {
        const row = d.rows[order[i]];
        _ = t.row(@as(u64, order[i]) + 1, i, s.chosen == order[i]);
        for (t.shown) |c| {
            const f = &d.fields[c];
            const text = try data.words(a, row[c], f.show, d.zone);
            if (f.show == .bar and f.most > 0 and (row[c] == .whole or row[c] == .number)) {
                const cell = t.cell(c);
                defer t.endCell();
                ui.look(cell).gap = 8;
                bar(ui, row[c], f.most);
                _ = widgets.text(ui, text);
            } else t.text(c, text);
        }
        t.endRow();
    }
    const did = t.done();
    if (did.pick) |p| s.chosen = order[p.at];
    if (did.command) |i| if (i == 3) {
        s.plain = false;
        ui.refresh();
    } else if (s.chosen) |at| {
        var out: std.Io.Writer.Allocating = .init(a);
        const w = &out.writer;
        switch (i) {
            0 => try line(a, w, d, d.rows[at]),
            1 => {
                const pairs = try a.alloc(data.Value.Pair, d.fields.len);
                for (pairs, d.fields, d.rows[at]) |*p, f, v| p.* = .{ .name = f.name, .value = v };
                try data.writeJson(w, .{ .record = pairs });
            },
            else => {
                for (d.fields, 0..) |f, c| if (!f.hidden) try w.print("{s}{s}", .{ if (c > 0) "\t" else "", try data.clean(a, f.heading()) });
                for (order) |r| {
                    try w.writeByte('\n');
                    try line(a, w, d, d.rows[r]);
                }
            },
        }
        ui.copy(out.written());
    };
    // Last, because it gives the rows another order.
    if (did.sort) |by| {
        s.sort = .{ .field = by.column, .down = by.down };
        s.reorder();
        ui.refresh();
    }
}

/// The layout that came with the data, once for each row.
fn cards(ui: *Ui, box: *Node, d: *const data.Data, s: *State, order: []const u32) !void {
    const own = try design.decode(ui.arena, d.view.?);
    const area = ui.begin("cards", .scroll, .{ .flex = 1, .role = .list });
    const view = ui.size(area)[1];
    const total = own.height * @as(f32, @floatFromInt(order.len));
    const limit = @max(0, total - view);
    s.top = std.math.clamp(s.top, 0, limit);
    // Only those in sight.
    const first: usize = @intFromFloat(@divFloor(s.top, own.height));
    const many: usize = @intFromFloat(@ceil(@max(view, 600) / own.height) + 1);
    area.props.scroll_top = @floatCast(s.top - @as(f64, @floatFromInt(first)) * own.height);
    ui.extra(area).extent = .{ .width = 1, .height = 1 };
    for (order[@min(first, order.len)..@min(first + many, order.len)]) |i| try design.put(ui, @as(u64, i) + 1, &own, d, d.rows[i]);
    ui.end();
    if (ui.scrolled(area, &s.top, limit)) ui.refresh();
    if (widgets.contextMenu(ui, box, "Data", &.{.{ .label = "Show as a table" }})) |_| {
        s.plain = true;
        ui.refresh();
    }
}

/// With a tab between fields, as spreadsheets take it.
fn line(a: Allocator, w: *std.Io.Writer, d: *const data.Data, row: []const data.Value) !void {
    var first = true;
    for (row, d.fields) |v, f| if (!f.hidden) {
        if (!first) try w.writeByte('\t');
        first = false;
        try w.writeAll(try data.words(a, v, f.show, d.zone));
    };
}

fn bar(ui: *Ui, v: data.Value, most: f64) void {
    const n: f64 = switch (v) {
        .whole => |n| @floatFromInt(n),
        .number => |n| n,
        else => 0,
    };
    const part = @abs(n) / most;
    const track = ui.begin(null, .box, .{ .width = .{ .number = BAR }, .height = .{ .number = 8 }, .border_radius = 4, .background = .token(Token.border) });
    defer ui.end();
    _ = track;
    const fill = ui.add(null, .box, .{ .height = .{ .number = 8 }, .border_radius = 4, .background = .token(Token.accent) });
    ui.look(fill).width = .{ .number = @floatCast(BAR * if (std.math.isFinite(part)) std.math.clamp(part, 0, 1) else 0) };
}

fn tree(ui: *Ui, d: *const data.Data, s: *State, o: Options) !void {
    const a = ui.arena;
    const lines = s.lines.items;
    const rows = try a.alloc(table.Outline, lines.len);
    for (rows, lines) |*r, l| r.* = .{ .level = l.level, .branch = l.value.branch(), .open = s.open.contains(l.id) };
    const t = table.begin(ui, "lines", .{
        .name = o.name,
        .columns = &.{ .{ .title = "Name", .width = .{ .flex = 2 }, .min = 120, .sorts = false }, .{ .title = "Value", .width = .{ .flex = 3 }, .min = 120, .sorts = false } },
        .count = lines.len,
        .row_height = o.row_height,
        .outline = rows,
        .menu = &.{ .{ .label = "Copy value" }, .{ .label = "Copy as JSON" } },
    });
    for (t.first..t.end) |i| {
        const l = lines[i];
        _ = t.row(l.id, i, s.chosen == @as(u32, @intCast(i)));
        for (t.shown) |c| t.text(c, if (c == 0) switch (l.name) {
            .text => |n| try data.clean(a, n),
            .index => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
        } else if (l.value.branch()) try std.fmt.allocPrint(a, "{d} {s}", .{ count(l.value), if (l.value == .list) "items" else "fields" }) else try data.words(a, l.value, .auto, d.zone));
        t.endRow();
    }
    const did = t.done();
    if (did.pick) |p| s.chosen = @intCast(p.at);
    if (did.command) |i| if (s.chosen) |at| if (at < lines.len) {
        var out: std.Io.Writer.Allocating = .init(a);
        const v = lines[at].value;
        if (i == 0 and !v.branch()) try out.writer.writeAll(try data.words(a, v, .auto, d.zone)) else try data.writeJson(&out.writer, v);
        ui.copy(out.written());
    };
    if (did.branch) |b| {
        const id = lines[b.row].id;
        if (b.open) try s.open.put(s.gpa, id, {}) else _ = s.open.remove(id);
        if (s.chosen != null and s.chosen.? > b.row) s.chosen = null;
        try s.unfold(d.tree.?);
        ui.refresh();
    }
}
