//! Effects in whole frames: which rects and glyphs have one, and when another
//! frame is needed for it.
const std = @import("std");
const types = @import("../core/types.zig");
const embedded = @import("../viewer/embedded.zig");
const ui_mod = @import("ui.zig");
const Host = ui_mod.Host;
const Ui = ui_mod.Ui;
const t = std.testing;

const plain = "fn effect(p: Pixel) -> vec4f { return p.color; }";
const lively = "fn effect(p: Pixel) -> vec4f { return vec4f(fract(p.time)); }";

fn frame(host: *Host, time: f64, still: bool, event: ui_mod.Event, build: *const fn (*Ui) void) !embedded.DrawList {
    try host.begin(.{ .width = 300, .height = 200, .time = time, .still = still }, event);
    while (try host.next()) |ui| build(ui);
    return (try host.finish()).drawList(2);
}

fn parts(ui: *Ui) void {
    ui.effect(300, plain);
    _ = ui.begin("all", .box, .{ .direction = .column, .@"align" = .start });
    defer ui.end();
    const box = ui.add("box", .box, .{ .width = .{ .number = 50 }, .height = .{ .number = 20 }, .border_radius = 6 });
    ui.look(box).effect = .{ .slot = 300, .values = &.{ 1, std.math.nan(f32), 3 } };
    const line = ui.add("line", .box, .{ .width = .{ .number = 50 }, .height = .{ .number = 20 }, .background = .{ .literal = "#ff0000" }, .border = .{ .width = .{ .uniform = 1 }, .color = .{ .literal = "#00ff00" } } });
    ui.look(line).effect = .{ .slot = 300, .on = .border };
    const word = ui.add("word", .text, .{ .content = "Gold" });
    ui.look(word).effect = .{ .slot = 300, .on = .text };
    const none = ui.add("none", .box, .{ .width = .{ .number = 50 }, .height = .{ .number = 20 }, .background = .{ .literal = "#ff0000" } });
    ui.look(none).effect = .{ .slot = 301 };
    const below = ui.add("below", .box, .{ .width = .{ .number = 50 }, .height = .{ .number = 20 }, .pose = .{ .y = 500 } });
    ui.look(below).effect = .{ .slot = 300 };
}

test "an effect colors only its part, and only where it can be seen" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    const list = try frame(&host, 1000, false, .none, parts);
    const paints = list.paints[0..list.paint_count];
    try t.expectEqual(3, paints.len);
    // The box has no color of its own.
    try t.expectEqual([4]f32{ 0, 0, 100, 40 }, paints[0].box);
    try t.expectEqual(0, list.rects[paints[0].first].color[3]);
    try t.expectEqual([8]f32{ 1, 0, 3, 0, 0, 0, 0, 0 }, paints[0].values);
    try t.expectEqual(12, paints[0].state[2]);
    // Four lines, after the background.
    try t.expectEqual(4, paints[1].count);
    try t.expectEqual(1, list.rects[paints[1].first].color[1]);
    try t.expectEqual(1, list.rects[paints[1].first - 1].color[0]);
    try t.expect(paints[2].glyphs == 1 and paints[2].count == 4);
    // Nothing in it changes by itself.
    try t.expectEqual(null, host.wait());
    try t.expectEqual(1, list.effect_count);
    host.viewer.effects.allowed = false;
    try t.expectEqual(0, (try frame(&host, 1010, false, .none, parts)).paint_count);
}

fn moving(ui: *Ui) void {
    ui.effect(300, lively);
    const node = ui.add("box", .box, .{ .width = .{ .number = 50 }, .height = .{ .number = 20 }, .interactive = .clickable });
    ui.look(node).effect = .{ .slot = 300 };
}

fn scrolled(ui: *Ui) void {
    ui.effect(300, lively);
    _ = ui.begin("space", .scroll, .{ .direction = .column, .height = .{ .number = 40 } });
    defer ui.end();
    _ = ui.add("first", .box, .{ .height = .{ .number = 60 } });
    moving(ui);
}

test "time passes only if it is used, can be seen, and motion is welcome" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    var list = try frame(&host, 2500, false, .none, moving);
    try t.expectEqual(2.5, list.paints[0].light[3]);
    try t.expectEqual(0, host.wait());
    list = try frame(&host, 2600, true, .none, moving);
    try t.expect(list.paint_count == 1 and list.paints[0].light[3] == 0);
    try t.expectEqual(null, host.wait());
    list = try frame(&host, 2700, false, .none, scrolled);
    try t.expectEqual(0, list.paint_count);
    try t.expectEqual(null, host.wait());
}

test "a hover comes over a moment, and the pointer is known" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    const build = struct {
        fn all(ui: *Ui) void {
            ui.effect(300, plain);
            const node = ui.add("box", .box, .{ .width = .{ .number = 50 }, .height = .{ .number = 20 }, .interactive = .clickable });
            ui.look(node).effect = .{ .slot = 300 };
        }
    }.all;
    var list = try frame(&host, 1000, false, .none, build);
    try t.expect(list.paints[0].light[0] < -1e5);
    list = try frame(&host, 1100, false, try host.read(.{ .kind = "move", .x = 10, .y = 5 }), build);
    try t.expectEqual([2]f32{ 20, 10 }, list.paints[0].light[0..2].*);
    try t.expectEqual(0, host.wait());
    list = try frame(&host, 1175, false, .none, build);
    try t.expectApproxEqAbs(0.5, list.paints[0].state[0], 0.01);
    list = try frame(&host, 1300, false, .none, build);
    try t.expectEqual(1, list.paints[0].state[0]);
    try t.expectEqual(null, host.wait());
}

test "an element that leaves keeps its effect, and fades with it" {
    var host = try Host.init(t.allocator);
    defer host.deinit();
    const build = struct {
        fn both(ui: *Ui) void {
            ui.effect(300, plain);
            const node = ui.add("stays", .box, .{ .width = .{ .number = 30 }, .height = .{ .number = 20 } });
            ui.look(node).effect = .{ .slot = 300 };
            const gone = ui.add("goes", .box, .{ .width = .{ .number = 50 }, .height = .{ .number = 20 }, .exit = .{ .opacity = 0, .scale = 0.5 }, .transition = .{ .duration = 100, .easing = .linear } });
            ui.look(gone).effect = .{ .slot = 300, .values = &.{7} };
        }
        fn one(ui: *Ui) void {
            const node = ui.add("stays", .box, .{ .width = .{ .number = 30 }, .height = .{ .number = 20 } });
            ui.look(node).effect = .{ .slot = 300 };
        }
    };
    _ = try frame(&host, 1000, false, .none, build.both);
    _ = try frame(&host, 1010, false, .none, build.one);
    var list = try frame(&host, 1060, false, .none, build.one);
    try t.expectEqual(2, list.paint_count);
    const last = list.paints[1];
    try t.expect(last.values[0] == 7 and last.first == 1);
    try t.expectApproxEqAbs(0.5, last.opacity[0], 0.01);
    try t.expectApproxEqAbs(1.5, last.light[2], 0.01);
    try t.expectApproxEqAbs(75, last.box[2], 1);
    list = try frame(&host, 1200, false, .none, build.one);
    try t.expectEqual(1, list.paint_count);
}
