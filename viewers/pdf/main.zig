//! Shows a PDF as one long column of pages. Only those in sight are drawn.
const std = @import("std");
const vp = @import("viewport");
const Ui = vp.ui.Ui;
const Token = vp.slots.TokenSlot;
const w = vp.widgets;

extern fn pdf_open(bytes: [*]const u8, len: usize) u32;
extern fn pdf_size(page: u32, size: *[2]f32) void;
extern fn pdf_draw(page: u32, scale: f32, size: *[2]u32) ?[*]const u8;

/// How many drawn pages are kept.
const KEPT = 4;
const GAP = 10;
const Drawn = struct { page: u32 = std.math.maxInt(u32), width: f32 = 0 };

const App = struct {
    file: vp.module.File,
    args: u32,
    pages: u32 = 0,
    first: u32 = 0,
    /// In each slot.
    drawn: [KEPT]Drawn = @splat(.{}),

    pub fn init(ctx: *vp.module.Context) !App {
        return .{ .args = try ctx.ask("", "args", .{}, ""), .file = try .open(ctx, "file") };
    }

    pub fn answered(app: *App, r: vp.module.Reply) void {
        const gpa = app.file.ctx.gpa;
        if (r.id == app.args) {
            const got = r.as(gpa, struct { args: []const []const u8 }) catch return;
            for (got.args, 0..) |arg, i| if (std.mem.eql(u8, arg, "--page") and i + 1 < got.args.len) {
                app.first = (std.fmt.parseInt(u32, got.args[i + 1], 10) catch 1) -| 1;
            };
            return;
        }
        if (!app.file.answered(r) or app.file.state != .done) return;
        app.pages = pdf_open(app.file.bytes.items.ptr, app.file.bytes.items.len);
        if (app.pages == 0) app.file.state = .failed;
        app.file.bytes.clearAndFree(gpa);
    }

    pub fn build(app: *App, ui: *Ui) void {
        app.page(ui) catch |err| ui.fail(err);
    }

    fn page(app: *App, ui: *Ui) !void {
        const back = ui.begin("page", .box, .{ .direction = .column, .flex = 1, .background = .token(Token.surface) });
        _ = back;
        defer ui.end();
        if (app.pages == 0) {
            _ = w.text(ui, if (app.file.state == .failed) "This document cannot be shown." else "…");
            return;
        }
        var size: [2]f32 = .{ 612, 792 };
        pdf_size(0, &size);
        // In a low place, more of a page is in sight if it is narrow.
        const width = @max(50, @min(ui.host.view.width - 24, std.math.clamp(ui.host.view.height * 1.2, 560, 1000)));
        const height = @round(width * size[1] / @max(1, size[0]));
        const rows = w.list(ui, "pages", .{ .name = app.file.name, .count = app.pages, .row_height = height + GAP });
        defer rows.close();
        const begun = ui.state("begun", bool, false);
        if (!begun.* and ui.size(rows.node)[1] > 0) {
            begun.* = true;
            if (app.first > 0) rows.reveal(@min(app.first, app.pages - 1));
        }
        // One at a time, so that the user can scroll on meanwhile.
        var room: u32 = 1;
        for (rows.first..@min(rows.end, rows.first + KEPT)) |i| {
            const row = rows.row(i, i);
            defer ui.end();
            ui.look(row).justify = .center;
            const n: u32 = @intCast(i);
            const slot = n % KEPT;
            const have = &app.drawn[slot];
            if ((have.page != n or have.width != width) and room > 0) {
                room -= 1;
                var own: [2]f32 = size;
                pdf_size(n, &own);
                // Sharper than the page is large, for screens with small pixels.
                const scale = @min(1.5 * width / @max(1, own[0]), 1800 / @max(1, @max(own[0], own[1])));
                var pixels: [2]u32 = undefined;
                if (pdf_draw(n, scale, &pixels)) |p| ui.picture(slot + 1, pixels[0], pixels[1], p[0 .. @as(usize, pixels[0]) * pixels[1] * 4]);
                have.* = .{ .page = n, .width = width };
            } else if (have.page != n or have.width != width) ui.wake(1);
            const name = try std.fmt.allocPrint(ui.arena, "Page {d} of {d}", .{ i + 1, app.pages });
            if (have.page == n) {
                const node = w.picture(ui, "drawn", .{}, .{ .slot = slot + 1, .name = name });
                ui.look(node).width = .{ .number = width };
                ui.look(node).height = .{ .number = height };
            } else {
                const node = ui.add("empty", .box, .{ .role = .img, .background = .token(Token.surface_raised) });
                node.props.name = name;
                ui.look(node).width = .{ .number = width };
                ui.look(node).height = .{ .number = height };
            }
        }
    }
};

comptime {
    vp.module.run(App);
}
pub const panic = vp.module.panic;
pub const std_options = vp.module.std_options;
