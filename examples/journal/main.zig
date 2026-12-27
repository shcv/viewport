//! An app that is a module (specs/modules.md): `vp run journal.wasm`. It has a
//! folder, a camera and the network only if the user gives it something for
//! them, and does what it can without.
const std = @import("std");
const vp = @import("viewport");
const Ui = vp.ui.Ui;
const Token = vp.slots.TokenSlot;
const w = vp.widgets;

const FILE = "journal.txt";
const MIRROR = 1;
const width = 320;
const height = 240;

const App = struct {
    ctx: *vp.module.Context,
    /// The whole file, and what is typed.
    text: std.ArrayList(u8) = .empty,
    line: std.ArrayList(u8) = .empty,
    address: std.ArrayList(u8) = .empty,
    /// The numbers of questions that are not answered yet.
    reading: u32 = 0,
    writing: u32 = 0,
    looking: u32 = 0,
    getting: u32 = 0,
    mirror: bool = false,
    /// There is a picture that the page does not show yet, and there is one.
    fresh: bool = false,
    seen: bool = false,
    picture: std.ArrayList(u8) = .empty,
    problem: []const u8 = "",

    pub fn init(ctx: *vp.module.Context) !App {
        return .{ .ctx = ctx, .reading = try ctx.ask("journal", "read", .{ .path = FILE }, "") };
    }

    pub fn answered(app: *App, r: vp.module.Reply) void {
        app.hear(r) catch |err| {
            app.problem = @errorName(err);
        };
    }

    fn hear(app: *App, r: vp.module.Reply) !void {
        const gpa = app.ctx.gpa;
        const why = r.failed orelse "";
        if (r.id == app.reading) {
            app.reading = 0;
            if (r.failed == null) try app.text.appendSlice(gpa, r.data) else if (!std.mem.eql(u8, why, "missing")) app.problem = "Nothing can be kept: it has no folder.";
        } else if (r.id == app.writing) {
            app.writing = 0;
            app.problem = if (r.failed == null) "" else if (std.mem.eql(u8, why, "denied")) "This line is not kept: the folder is only to read, or there is none." else "This line is not kept.";
        } else if (r.id == app.looking) {
            app.looking = 0;
            if (r.failed != null) {
                app.mirror = false;
                app.problem = if (std.mem.eql(u8, why, "denied")) "It has no camera." else "The camera does not work.";
            } else if (app.mirror) {
                app.picture.clearRetainingCapacity();
                try app.picture.appendSlice(gpa, r.data);
                app.fresh = true;
                try app.look();
            }
        } else if (r.id == app.getting) {
            app.getting = 0;
            const status = if (r.failed == null) (try r.as(gpa, struct { status: u16 })).status else 0;
            if (status == 200) {
                app.problem = "";
                app.line.clearRetainingCapacity();
                const first = std.mem.sliceTo(r.data, '\n');
                try app.line.appendSlice(gpa, if (std.unicode.utf8ValidateSlice(first)) first[0..@min(first.len, 200)] else "");
            } else app.problem = if (std.mem.eql(u8, why, "denied")) "It may not go there." else "Nothing came from there.";
        }
    }

    fn look(app: *App) !void {
        app.looking = try app.ctx.ask("mirror", "frame", .{ .width = width, .height = height }, "");
    }

    /// Put the line at the end of the file.
    fn add(app: *App) !void {
        const gpa = app.ctx.gpa;
        const text = std.mem.trim(u8, app.line.items, " ");
        if (text.len == 0) return;
        const day = std.time.epoch.EpochSeconds{ .secs = @intCast(@divFloor(app.ctx.date(), 1000)) };
        const date = day.getEpochDay().calculateYearDay();
        const month = date.calculateMonthDay();
        const from = app.text.items.len;
        try app.text.print(gpa, "{d}-{d:0>2}-{d:0>2} {s}\n", .{ date.year, month.month.numeric(), month.day_index + 1, text });
        app.writing = try app.ctx.ask("journal", "write", .{ .path = FILE, .at_end = true }, app.text.items[from..]);
        app.line.clearRetainingCapacity();
    }

    pub fn build(app: *App, ui: *Ui) void {
        app.page(ui) catch |err| ui.fail(err);
    }

    fn page(app: *App, ui: *Ui) !void {
        const gpa = app.ctx.gpa;
        _ = ui.begin("page", .box, .{ .direction = .row, .flex = 1, .gap = 16, .padding = .{ .uniform = 16 }, .background = .token(Token.surface) });
        defer ui.end();
        {
            _ = ui.begin("lines", .box, .{ .direction = .column, .flex = 1, .gap = 10 });
            defer ui.end();
            _ = w.heading(ui, "Journal");
            {
                _ = w.row(ui, 8);
                defer ui.end();
                const field = w.fieldNode(ui, "line", .{ .name = "A line for today", .value = app.line.items, .placeholder = "What happened?" });
                ui.look(field).flex = 1;
                if (ui.edited(field)) |v| try set(gpa, &app.line, v);
                if (w.button(ui, "add", .{ .label = "Add", .primary = true }) or ui.submitted(field)) {
                    try app.add();
                    ui.refresh();
                }
            }
            if (app.problem.len > 0) {
                const node = w.text(ui, app.problem);
                ui.look(node).color = .token(Token.error_token);
            }
            var all: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeScalar(u8, app.text.items, '\n');
            while (it.next()) |line| try all.append(ui.arena, line);
            const rows = w.list(ui, "days", .{ .name = "Lines", .count = all.items.len, .row_height = 28 });
            defer rows.close();
            for (rows.first..rows.end) |i| {
                _ = rows.row(i, i);
                defer ui.end();
                // The last one first.
                _ = w.text(ui, all.items[all.items.len - 1 - i]);
            }
        }
        _ = ui.begin("side", .box, .{ .direction = .column, .width = .{ .number = 260 }, .gap = 10 });
        defer ui.end();
        if (w.checkbox(ui, "mirror", .{ .label = "Mirror", .checked = app.mirror })) {
            app.mirror = !app.mirror;
            app.problem = "";
            app.seen = false;
            if (app.mirror and app.looking == 0) try app.look();
            ui.refresh();
        }
        if (app.mirror) {
            if (app.fresh) {
                ui.picture(MIRROR, width, height, app.picture.items);
                app.fresh = false;
                app.seen = true;
            }
            if (app.seen) _ = w.picture(ui, "picture", .{ .width = .{ .number = 260 }, .height = .{ .number = 195 }, .border_radius = 8 }, .{ .slot = MIRROR, .name = "Mirror" });
        }
        const field = w.fieldNode(ui, "address", .{ .name = "Address of a line", .value = app.address.items, .placeholder = "https://" });
        if (ui.edited(field)) |v| try set(gpa, &app.address, v);
        if (w.button(ui, "get", .{ .label = "Get a line", .disabled = app.getting != 0 or app.address.items.len == 0 }) or ui.submitted(field))
            app.getting = try app.ctx.ask("web", "fetch", .{ .url = app.address.items }, "");
    }
};

fn set(gpa: std.mem.Allocator, list: *std.ArrayList(u8), text: []const u8) !void {
    const own = try gpa.dupe(u8, text);
    defer gpa.free(own);
    list.clearRetainingCapacity();
    try list.appendSlice(gpa, own);
}

comptime {
    vp.module.run(App);
}
pub const panic = vp.module.panic;
pub const std_options = vp.module.std_options;
