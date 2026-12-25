//! The app that the remote viewer's demo, tests and profile run: buttons, a
//! form, a dialog and a table of 100,000 rows.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ui_mod = @import("ui.zig");
const w = @import("widgets.zig");
const table = @import("table.zig");
const Ui = ui_mod.Ui;

pub const ROWS = 100_000;

const Text = struct {
    bytes: [64]u8 = undefined,
    len: usize = 0,

    pub fn get(self: *const Text) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn set(self: *Text, s: []const u8) void {
        self.len = @min(s.len, self.bytes.len);
        @memcpy(self.bytes[0..self.len], s[0..self.len]);
    }
};

const columns = [_]table.Column{
    .{ .title = "Part", .width = .{ .flex = 1 } },
    .{ .title = "Price", .width = .{ .fixed = 110 }, .end = true },
    .{ .title = "Number", .width = .{ .fixed = 90 }, .end = true },
};

pub const App = struct {
    count: u32 = 0,
    name: Text = .{},
    title: Text = .{},
    verbose: bool = false,
    dialog: bool = false,
    order: []u32,
    sort: ?table.Sort = null,
    selected: ?u32 = null,

    pub fn init(gpa: Allocator, rows: usize) !App {
        const order = try gpa.alloc(u32, rows);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        return .{ .order = order };
    }

    pub fn deinit(self: *App, gpa: Allocator) void {
        gpa.free(self.order);
    }

    pub fn price(id: u32) f64 {
        return @as(f64, @floatFromInt((id *% 7919) % 100_003)) / 100;
    }

    fn before(sort: table.Sort, a: u32, b: u32) bool {
        const x, const y = if (sort.column == 1) .{ price(a), price(b) } else .{ @as(f64, @floatFromInt(a)), @as(f64, @floatFromInt(b)) };
        return if (sort.down) x > y else x < y;
    }

    pub fn build(ctx: *anyopaque, ui: *Ui) void {
        const self: *App = @ptrCast(@alignCast(ctx));
        const top = ui.parent().?;
        ui.look(top).padding = .{ .uniform = 12 };
        ui.look(top).gap = 8;
        _ = w.heading(ui, "Parts");
        {
            _ = w.row(ui, 8);
            defer ui.end();
            if (w.button(ui, "add", .{ .label = "Add", .primary = true })) self.count += 1;
            if (w.button(ui, "reset", .{ .label = "Reset", .disabled = self.count == 0 })) self.count = 0;
            const settings = w.buttonNode(ui, "settings", .{ .label = "Settings" });
            if (ui.clicked(settings)) self.dialog = true;
            w.tooltip(ui, settings, "Change the title");
            _ = w.text(ui, std.fmt.allocPrint(ui.arena, "Count: {d}", .{self.count}) catch "");
        }
        if (w.field(ui, "name", .{ .name = "Name", .value = self.name.get(), .placeholder = "Your name" })) |v| self.name.set(v);
        _ = w.text(ui, std.fmt.allocPrint(ui.arena, "Hello, {s}", .{self.name.get()}) catch "");
        if (self.title.len > 0) _ = w.text(ui, std.fmt.allocPrint(ui.arena, "Title: {s}", .{self.title.get()}) catch "");
        if (w.checkbox(ui, "verbose", .{ .label = "Verbose", .checked = self.verbose })) self.verbose = !self.verbose;

        const t = table.begin(ui, "parts", .{ .name = "Parts", .columns = &columns, .count = self.order.len, .sort = self.sort });
        for (t.first..t.end) |i| {
            const id = self.order[i];
            _ = t.row(id, i, self.selected == id);
            for (t.shown) |c| switch (c) {
                0 => t.text(c, std.fmt.allocPrint(ui.arena, "Part {d}", .{id}) catch ""),
                1 => t.text(c, std.fmt.allocPrint(ui.arena, "{d:.2}", .{price(id)}) catch ""),
                else => t.text(c, std.fmt.allocPrint(ui.arena, "{d}", .{id}) catch ""),
            };
            t.endRow();
        }
        const did = t.done();
        if (did.pick) |p| self.selected = self.order[p.at];
        if (did.sort) |s| {
            self.sort = s;
            std.mem.sort(u32, self.order, s, before);
        }

        if (self.dialog) {
            const d = w.dialog(ui, "settings dialog", "Settings", 320);
            if (w.field(ui, "title", .{ .name = "Title", .value = self.title.get() })) |v| self.title.set(v);
            {
                _ = w.row(ui, 8);
                defer ui.end();
                if (w.button(ui, "close", .{ .label = "Close", .primary = true })) self.dialog = false;
            }
            ui.end();
            if (ui.dismissed(d)) self.dialog = false;
        }
    }
};
