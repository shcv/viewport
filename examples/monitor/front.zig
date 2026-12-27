//! The part of the monitor that runs beside the user. It draws, and only the
//! numbers come from the other computer.
const std = @import("std");
const vp = @import("viewport");
const Ui = vp.ui.Ui;
const Token = vp.slots.TokenSlot;
const w = vp.widgets;

/// What the program says each time. `main.zig` writes the same.
const Reading = struct { host: []const u8 = "", load: f32 = 0, cores: u32 = 1, used: f32 = 0, memory: f32 = 1 };
const MANY = 60;
const paces = [_]u32{ 1000, 250 };

const App = struct {
    ctx: *vp.module.Context,
    hearing: u32,
    now: Reading = .{},
    host: [64]u8 = undefined,
    past: [MANY]f32 = @splat(0),
    count: usize = 0,
    fast: bool = false,
    problem: []const u8 = "",

    pub fn init(ctx: *vp.module.Context) !App {
        return .{ .ctx = ctx, .hearing = try ctx.ask("computer", "hear", .{}, "") };
    }

    pub fn answered(app: *App, r: vp.module.Reply) void {
        if (r.id != app.hearing) return;
        app.hear(r) catch {
            app.problem = "It says something that is not clear.";
        };
    }

    fn hear(app: *App, r: vp.module.Reply) !void {
        if (r.failed) |why| {
            app.problem = if (std.mem.eql(u8, why, "denied")) "It has no program to ask." else "The program has ended.";
            return;
        }
        app.hearing = try app.ctx.ask("computer", "hear", .{}, "");
        const got = try std.json.parseFromSlice(Reading, app.ctx.gpa, r.data, .{ .ignore_unknown_fields = true });
        defer got.deinit();
        app.now = got.value;
        const n = @min(app.host.len, got.value.host.len);
        @memcpy(app.host[0..n], got.value.host[0..n]);
        app.now.host = app.host[0..n];
        std.mem.copyForwards(f32, app.past[0 .. MANY - 1], app.past[1..]);
        app.past[MANY - 1] = app.busy();
        app.count += 1;
    }

    fn busy(app: *const App) f32 {
        return std.math.clamp(app.now.load / @as(f32, @floatFromInt(@max(1, app.now.cores))), 0, 1);
    }

    pub fn build(app: *App, ui: *Ui) void {
        app.page(ui) catch |err| ui.fail(err);
    }

    fn page(app: *App, ui: *Ui) !void {
        _ = ui.begin("page", .box, .{ .direction = .column, .gap = 14, .padding = .{ .uniform = 24 }, .flex = 1 });
        defer ui.end();
        if (app.count == 0) {
            _ = w.text(ui, if (app.problem.len > 0) app.problem else "Waiting for the first numbers…");
            return;
        }
        _ = w.heading(ui, app.now.host);
        try bar(ui, "Processors", app.busy(), try std.fmt.allocPrint(ui.arena, "{d:.2} of {d} busy", .{ app.now.load, app.now.cores }));
        try bar(ui, "Memory", app.now.used / @max(0.001, app.now.memory), try std.fmt.allocPrint(ui.arena, "{d:.1} of {d:.1} GB", .{ app.now.used, app.now.memory }));
        {
            const all = ui.begin("past", .box, .{ .direction = .row, .@"align" = .end, .gap = 2, .height = .{ .number = 90 }, .role = .img });
            all.props.name = "The processors over time";
            defer ui.end();
            for (app.past) |v| {
                const one = ui.add(null, .box, .{ .flex = 1, .border_radius = 2, .background = .token(Token.accent) });
                ui.look(one).height = .{ .number = @max(2, v * 90) };
            }
        }
        if (w.checkbox(ui, "fast", .{ .label = "Four times a second", .checked = app.fast })) {
            app.fast = !app.fast;
            var own: [16]u8 = undefined;
            _ = try app.ctx.ask("computer", "say", .{}, try std.fmt.bufPrint(&own, "{d}", .{paces[@intFromBool(app.fast)]}));
        }
        if (app.problem.len > 0) _ = w.text(ui, app.problem);
    }

    fn bar(ui: *Ui, name: []const u8, part: f32, words: []const u8) !void {
        const box = ui.begin(name, .box, .{ .direction = .column, .gap = 4, .role = .group });
        box.props.name = name;
        defer ui.end();
        _ = w.text(ui, try std.fmt.allocPrint(ui.arena, "{s}: {s}", .{ name, words }));
        const track = ui.begin("track", .box, .{ .direction = .row, .height = .{ .number = 10 }, .border_radius = 5, .background = .token(Token.surface_raised) });
        _ = track;
        defer ui.end();
        const filled = ui.add("filled", .box, .{ .border_radius = 5, .background = .token(Token.accent) });
        ui.look(filled).flex = std.math.clamp(part, 0.01, 1);
        ui.look(ui.add("free", .box, .{})).flex = 1.001 - std.math.clamp(part, 0.01, 1);
    }
};

comptime {
    vp.module.run(App);
}
pub const panic = vp.module.panic;
pub const std_options = vp.module.std_options;
