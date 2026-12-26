//! Metal, an engraved coin and bars that light up, made with effects: small
//! functions that color pixels, in `effects/`. All of them have a plain color
//! for where there are no effects, and nothing here handles the pointer.
const std = @import("std");
const vp = @import("viewport");
const w = vp.widgets;
const Ui = vp.ui.Ui;
const print = @import("gallery.zig").print;

const metal = @embedFile("effects/metal.wgsl");
/// The app chooses the numbers, from 256.
const Slot = enum(u32) { sheen = 256, coin, lamp, card };
pub const sources = [_]struct { Slot, []const u8 }{
    .{ .sheen, metal ++ @embedFile("effects/sheen.wgsl") },
    .{ .coin, metal ++ @embedFile("effects/coin.wgsl") },
    .{ .lamp, metal ++ @embedFile("effects/lamp.wgsl") },
    .{ .card, metal ++ @embedFile("effects/card.wgsl") },
};

const Metal = struct { name: []const u8, plain: []const u8 };
const metals = [_]Metal{
    .{ .name = "Copper", .plain = "#c08058" },
    .{ .name = "Silver", .plain = "#b4bcc4" },
    .{ .name = "Gold", .plain = "#d8a93c" },
    .{ .name = "Platinum", .plain = "#ccd2e4" },
};

pub const colors = [_]vp.embedded.Viewer.Colors.Color{
    .{ .surface, "#07090c" },        .{ .surface_raised, "#0e1116" }, .{ .text_primary, "#ece6d8" },
    .{ .text_secondary, "#a39c8b" }, .{ .border, "#38332a" },         .{ .accent, "#d8a93c" },
    .{ .text_on_accent, "#2a1a02" }, .{ .focus_ring, "#fff1b0" },
};

/// The standard controls in gold.
const style: vp.style.Style = style: {
    var s = vp.style.Style.make(.{ .corner = 9 });
    s.look(.primary).background = .{ .literal = metals[2].plain };
    s.look(.primary).border = null;
    s.look(.primary).effect = .{ .slot = @intFromEnum(Slot.sheen), .values = &.{ 2, 0.12, 2.5 } };
    s.look(.primary_label).weight = .bold;
    s.look(.slider_done).background = .{ .literal = metals[2].plain };
    s.look(.slider_done).effect = .{ .slot = @intFromEnum(Slot.sheen), .values = &.{ 2, 0, 1 } };
    break :style s;
};

pub const Materials = struct {
    metal: usize = 2,
    depth: f32 = 60,
    orders: u32 = 0,

    pub fn build(m: *Materials, ui: *Ui) void {
        for (sources) |s| ui.effect(@intFromEnum(s[0]), s[1]);
        const outer = ui.style;
        defer ui.style = outer;
        ui.style = &style;
        const area = w.area(ui, "materials", 0);
        defer area.end();
        ui.look(area.node).flex = 1;
        _ = ui.begin("wall", .box, .{ .direction = .row, .gap = 26, .padding = .{ .uniform = 12 } });
        defer ui.end();

        for (metals, 0..) |one, i| {
            const bar = ui.add(i, .box, .{ .width = .{ .number = 5 }, .border_radius = 2.5 });
            ui.look(bar).background = .{ .literal = one.plain };
            m.put(ui, bar, .lamp, .background, i, 0);
        }
        _ = ui.begin("rest", .box, .{ .direction = .column, .gap = 26, .flex = 1 });
        defer ui.end();
        {
            _ = ui.begin("titles", .box, .{ .direction = .row, .wrap = true, .gap = 30 });
            defer ui.end();
            for (metals, 0..) |one, i| {
                const title = ui.add(i, .text, .{ .size = 46, .weight = .bold, .role = .heading });
                title.props.content = one.name;
                ui.look(title).color = .{ .literal = one.plain };
                m.put(ui, title, .sheen, .text, i, 0.05);
            }
        }
        m.card(ui);
    }

    fn card(m: *Materials, ui: *Ui) void {
        const one = metals[m.metal];
        const node = ui.begin("card", .box, .{ .direction = .row, .wrap = true, .@"align" = .center, .gap = 30, .padding = .{ .uniform = 28 }, .border_radius = 18, .max_width = 760, .background = .{ .literal = "#12151b" } });
        defer ui.end();
        m.put(ui, node, .card, .background, m.metal, 0);
        const coin = ui.add("coin", .box, .{ .role = .img, .width = .{ .number = 200 }, .height = .{ .number = 200 }, .border_radius = 100 });
        coin.props.name = print(ui, "A coin of {s}", .{one.name});
        ui.look(coin).background = .{ .literal = one.plain };
        m.put(ui, coin, .coin, .background, m.metal, m.depth / 20);

        _ = ui.begin("words", .box, .{ .direction = .column, .gap = 14, .flex = 1, .min_width = 260 });
        defer ui.end();
        const title = ui.add("title", .text, .{ .size = 30, .weight = .bold, .role = .heading });
        title.props.content = print(ui, "The {s} coin", .{one.name});
        ui.look(title).color = .{ .literal = one.plain };
        m.put(ui, title, .sheen, .text, m.metal, 0.05);
        const note = w.text(ui, "Move the pointer over it. The light follows, and the app does nothing for it.");
        ui.look(note).max_width = 380;
        var names: [metals.len][]const u8 = undefined;
        for (metals, &names) |from, *to| to.* = from.name;
        if (w.tabs(ui, "metal", "Metal", &names, m.metal)) |i| m.metal = i;
        if (w.slider(ui, "depth", .{ .name = "Depth of the engraving", .value = m.depth, .label = print(ui, "{d:.0}%", .{m.depth}) })) |v| m.depth = v;
        {
            _ = ui.begin("order", .box, .{ .direction = .row, .@"align" = .center, .gap = 14 });
            defer ui.end();
            if (w.button(ui, "strike", .{ .label = "Strike a coin", .primary = true })) {
                m.orders += 1;
                ui.refresh();
            }
            const count = w.text(ui, print(ui, "{d} made", .{m.orders}));
            count.props.role = .status;
        }
    }

    fn put(_: *Materials, ui: *Ui, node: *vp.ui.Node, slot: Slot, on: @FieldType(vp.types.Effect, "on"), which: usize, second: f32) void {
        const values = ui.arena.dupe(f32, &.{ @floatFromInt(which), second }) catch return;
        ui.look(node).effect = .{ .slot = @intFromEnum(slot), .on = on, .values = values };
    }
};
