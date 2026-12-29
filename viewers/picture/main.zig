//! Shows one picture, as large as fits. A press shows it in its own size.
const std = @import("std");
const vp = @import("viewport");
const Ui = vp.ui.Ui;
const w = vp.widgets;

extern fn picture_decode(bytes: [*]const u8, len: usize, most: u32, size: *[4]u32) ?[*]const u8;

const SLOT = 1;
/// The longer side of what is kept. Screens are rarely larger.
const MOST = 2048;

const App = struct {
    file: vp.module.File,
    /// Of the file's picture, and of the one that is shown.
    size: [4]u32 = @splat(0),
    pixels: ?[]const u8 = null,
    sent: bool = false,
    whole: bool = true,
    problem: bool = false,

    pub fn init(ctx: *vp.module.Context) !App {
        return .{ .file = try .open(ctx, "file") };
    }

    pub fn answered(app: *App, r: vp.module.Reply) void {
        if (!app.file.answered(r)) return;
        if (app.file.state != .done) return;
        const bytes = &app.file.bytes;
        if (picture_decode(bytes.items.ptr, bytes.items.len, MOST, &app.size)) |p| {
            app.pixels = p[0 .. @as(usize, app.size[2]) * app.size[3] * 4];
        } else app.problem = true;
        bytes.clearAndFree(app.file.ctx.gpa);
    }

    pub fn build(app: *App, ui: *Ui) void {
        app.page(ui) catch |err| ui.fail(err);
    }

    fn page(app: *App, ui: *Ui) !void {
        const area = ui.begin("page", .scroll, .{ .direction = .column, .flex = 1, .@"align" = .center, .justify = .center });
        defer ui.end();
        const offset = ui.state("offset", f64, 0);
        ui.follow(area, offset);
        const pixels = app.pixels orelse {
            _ = w.text(ui, if (app.problem or app.file.state == .failed) "This picture cannot be shown." else "…");
            return;
        };
        if (!app.sent) ui.picture(SLOT, app.size[2], app.size[3], pixels);
        app.sent = true;
        const size = [2]f32{ @floatFromInt(app.size[0]), @floatFromInt(app.size[1]) };
        const view = &ui.host.view;
        // Never larger than it is.
        const scale = if (app.whole) @min(1, @min(view.width / size[0], view.height / size[1])) else 1;
        const node = w.picture(ui, "picture", .{ .interactive = .clickable }, .{ .slot = SLOT, .name = try std.fmt.allocPrint(ui.arena, "{s}, {d} by {d}", .{ app.file.name, app.size[0], app.size[1] }) });
        ui.look(node).width = .{ .number = @max(1, size[0] * scale) };
        ui.look(node).height = .{ .number = @max(1, size[1] * scale) };
        if (ui.clicked(node)) {
            app.whole = !app.whole;
            offset.* = 0;
            ui.refresh();
        }
    }
};

comptime {
    vp.module.run(App);
}
pub const panic = vp.module.panic;
pub const std_options = vp.module.std_options;
