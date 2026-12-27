//! Draws what a program shows, once the page around it is laid out.
const std = @import("std");
const vp = @import("viewport");
const app_mod = @import("app.zig");
const App = app_mod.App;
const Pane = app_mod.Pane;
const screens = @import("screen.zig");
const Screen = screens.Screen;
const Pty = @import("pty.zig").Pty;
const Theme = screens.Theme;
const Rect = vp.ComputedLayout;
const FACE = app_mod.FACE;
const BOLD = app_mod.BOLD;

/// For this long a program may keep an unfinished picture to itself.
const HOLD = 0.15;

const MATCH: screens.Color = .{ 240, 200, 80 };
const CURRENT: screens.Color = .{ 255, 140, 40 };
const INK: screens.Color = .{ 20, 20, 20 };

pub fn pane(app: *App, host: *vp.ui.Host, p: *Pane, scale: f32) !void {
    const screen = p.screen;
    const frame = &host.frame.?;
    if (p.guest() != null) {
        p.bounds = frame.bounds(p.node) orelse return;
        return;
    }
    const area = vp.Surface.get(&frame.tree, p.node) orelse return;
    p.bounds = area.bounds;
    const stack = host.view.stack.?;
    const face = stack.faces.?.get(FACE);
    const metrics = stack.measureLine("M" ** 16, .{ .size = face.size, .family = face.family });
    const config = &app.config;
    app.scale = scale;
    // Whole pixels up and down, so that lines and blocks meet.
    app.cell = .{ metrics.width / 16, @max(1, @round(face.size * config.cell_height * scale)) / scale };
    screen.line = app.cell[1];
    const cols = @max(2, (area.bounds.width - 2 * config.padding[0]) / app.cell[0]);
    const rows = @max(1, (area.bounds.height - 2 * config.padding[1]) / app.cell[1]);
    const size: Pty.Size = .{ .cols = @intFromFloat(@min(cols, 1000)), .rows = @intFromFloat(@min(rows, 1000)), .width = @intFromFloat(@min(area.bounds.width * scale, 65535)), .height = @intFromFloat(@min(area.bounds.height * scale, 65535)) };
    if (!std.meta.eql(size, p.size)) {
        p.unhint();
        p.size = size;
        try screen.resize(size.cols, size.rows, .{ @intFromFloat(@max(1, @round(app.cell[0] * scale))), @intFromFloat(@max(1, app.cell[1] * scale)) });
        p.pty.resize(size);
        p.send();
    }
    // The letters on links stay where they are.
    if (screen.rows.items.len == 0 or (p.hints == null and !p.waits(HOLD))) try screen.update();

    const a = frame.arena;
    const theme = app.theme();
    const pen: Pen = .{ .app = app, .theme = theme, .area = area, .a = a, .line_height = app.cell[1] / face.size, .size = face.size };
    const images = try screen.shown(a);
    try show(pen, host, p, images, .back);
    for (screen.rows.items, 0..) |*row, y| {
        if (p.covers(y)) continue;
        for (row.backs.items) |s| try pen.fill(s, y, s.color);
        if (row.chosen) |r| try pen.fill(.{ .col = r[0], .cols = r[1] + 1 - r[0], .color = theme.selection }, y, theme.selection);
    }
    const matches = try screen.matches(a);
    for (matches) |m| try pen.fill(.{ .col = m.col, .cols = m.cols, .color = MATCH }, m.row, if (m.current) CURRENT else MATCH);
    try show(pen, host, p, images, .under);
    for (screen.rows.items, 0..) |*row, y| {
        if (p.covers(y)) continue;
        for (row.runs.items) |*run| {
            if (app.fonts) |f| if (run.drawn == 0 and run.text[0] >= 0x80) f.need(f.context, firstOf(run.text));
            try pen.write(run, y, run.color);
        }
        for (row.lines.items) |l| try pen.line(l, y);
    }
    // Whatever color it has, a match is dark on yellow.
    for (matches) |m| for (screen.rows.items[m.row].runs.items) |*run| {
        const from = @max(run.col, m.col);
        const to = @min(run.col + run.cols, m.col + m.cols);
        if (from >= to or run.drawn != 0) continue;
        const plain = run.text.len == run.cols;
        try pen.write(&.{ .col = from, .cols = to - from, .color = INK, .text = if (plain) run.text[from - run.col .. to - run.col] else run.text, .bold = run.bold, .italic = run.italic }, m.row, INK);
    };
    if (p.link) |l| {
        for (l.spans) |s| if (s.row < screen.rows.items.len) try pen.line(.{ .span = .{ .col = s.col, .cols = s.cols, .color = theme.fg }, .kind = .under }, s.row);
        // What it says may not be where it goes.
        if (l.hidden) {
            const last = screen.rows.items.len -| 1;
            const over = for (l.spans) |s| {
                if (s.row == last) break true;
            } else false;
            const most = @max(1, screen.cols -| 1);
            var end = @min(l.address.len, most);
            while (end < l.address.len and end > 0 and l.address[end] & 0xC0 == 0x80) end -= 1;
            try pen.label(l.address[0..end], 0, if (over) 0 else last, theme.fg, theme.bg);
        }
    }

    const cur = &screen.cursor;
    const focused = host.viewer.core.focus_node == p.node;
    if (cur.viewport_has_value and p.hints == null) {
        const x = cur.viewport_x - @intFromBool(cur.wide_tail);
        const at = pen.cellBox(x, cur.viewport_y, 1);
        if (focused) host.caret = .{ .x = area.bounds.x + at.x, .y = area.bounds.y + at.y, .width = at.width, .height = at.height };
        const composed = if (focused) host.composed.items else "";
        if (composed.len > 0) {
            // Not typed yet, so only the terminal knows it.
            const width = stack.measureLine(composed, .{ .size = face.size, .family = face.family }).width;
            const n: u16 = @intFromFloat(@min(1000, @ceil(width / app.cell[0] - 0.01)));
            const from: u16 = @min(x, screen.cols -| n);
            if (app.fonts) |f| {
                var it = (std.unicode.Utf8View.init(composed) catch std.unicode.Utf8View.initUnchecked("")).iterator();
                while (it.nextCodepoint()) |letter| if (letter >= 0x80) f.need(f.context, letter);
            }
            try pen.fill(.{ .col = from, .cols = n, .color = theme.bg }, cur.viewport_y, theme.bg);
            try pen.write(&.{ .col = from, .cols = n, .color = theme.fg, .text = composed }, cur.viewport_y, theme.fg);
            try pen.line(.{ .span = .{ .col = from, .cols = n, .color = theme.fg }, .kind = .under }, cur.viewport_y);
        } else if (cur.visible and (p.lit or !focused)) try pen.cursor(screen, x, focused);
    }
    try show(pen, host, p, images, .over);
    try tidy(host, p);

    if (p.hints) |*h| for (h.links, 0..) |l, i| {
        const name = h.name(i);
        if (h.typed > 0 and name[0] != h.first) continue;
        try pen.label(try a.dupe(u8, name[h.typed..h.length]), l.spans[0].col, l.spans[0].row, MATCH, INK);
    };
    if (screen.progress) |now| {
        const whole = area.bounds.width;
        const width = if (now.percent) |v| whole * @as(f32, @floatFromInt(v)) / 100 else whole;
        const color: screens.Color = switch (now.state) {
            .failed => .{ 220, 60, 60 },
            .paused => .{ 220, 170, 40 },
            else => .{ 70, 140, 230 },
        };
        try pen.veil(.{ .x = 0, .y = 0, .width = width, .height = 2 }, color, if (now.percent == null) 0.5 else 1);
    }
    if (p.bar) |bar| {
        const r = p.thumb(area.bounds.height);
        const wide: f32 = if (bar == .wide) 8 else 4;
        try pen.veil(.{ .x = area.bounds.width - wide - 1, .y = r[0], .width = wide, .height = r[1] }, theme.fg, if (bar == .wide) 0.6 else 0.35);
    }
    if (!p.used and config.dimmed < 1) try pen.veil(.{ .x = 0, .y = 0, .width = area.bounds.width, .height = area.bounds.height }, screens.color(screen.colors.background), 1 - config.dimmed);
}

/// Pictures are copied once for each part of one that shows.
fn show(pen: Pen, host: *vp.ui.Host, p: *Pane, images: []const screens.Image, layer: @FieldType(screens.Image, "layer")) !void {
    const pictures = &host.viewer.pictures;
    for (images) |i| {
        if (i.layer != layer) continue;
        const known: ?*Pane.Picture = for (p.pictures.items) |*k| {
            if (k.id == i.id and std.mem.eql(u32, &k.source, &i.source)) break k;
        } else null;
        const own = known orelse new: {
            const own = try p.pictures.addOne(pen.app.gpa);
            own.* = .{ .id = i.id, .source = i.source, .slot = p.slots.*, .generation = null };
            p.slots.* += 1;
            break :new own;
        };
        own.seen = true;
        if (own.generation != i.generation) {
            const got = try p.screen.pixels(pen.a, i) orelse continue;
            pictures.set(own.slot, got.size[0], got.size[1], got.rgba) catch continue;
            own.generation = i.generation;
        }
        const s = pen.app.scale;
        try pen.area.draw(.image, .{
            .x = pen.app.config.padding[0] + @as(f32, @floatFromInt(i.col)) * pen.app.cell[0] + @as(f32, @floatFromInt(i.offset[0])) / s,
            .y = pen.app.config.padding[1] + @as(f32, @floatFromInt(i.row)) * pen.app.cell[1] + @as(f32, @floatFromInt(i.offset[1])) / s,
            .width = @as(f32, @floatFromInt(i.size[0])) / s,
            .height = @as(f32, @floatFromInt(i.size[1])) / s,
        }, .{ .picture = .{ .slot = own.slot }, .fit = .fill });
    }
}

/// Those out of sight are not kept a second time.
fn tidy(host: *vp.ui.Host, p: *Pane) !void {
    var i: usize = 0;
    while (i < p.pictures.items.len) {
        const k = &p.pictures.items[i];
        if (k.seen) {
            k.seen = false;
            i += 1;
        } else {
            host.viewer.pictures.remove(k.slot);
            _ = p.pictures.swapRemove(i);
        }
    }
}

const Pen = struct {
    app: *const App,
    theme: *const Theme,
    area: vp.Surface,
    a: std.mem.Allocator,
    size: f32,
    line_height: f32,

    /// To the nearest pixel, so that neighbors share their edge.
    fn snap(p: Pen, v: f32, from: f32) f32 {
        return @round((v + from) * p.app.scale) / p.app.scale - from;
    }

    fn cellBox(p: Pen, col: usize, row: usize, cols: usize) Rect {
        const b = p.area.bounds;
        const x0 = p.snap(p.app.config.padding[0] + @as(f32, @floatFromInt(col)) * p.app.cell[0], b.x);
        const x1 = p.snap(p.app.config.padding[0] + @as(f32, @floatFromInt(col + cols)) * p.app.cell[0], b.x);
        const y0 = p.snap(p.app.config.padding[1] + @as(f32, @floatFromInt(row)) * p.app.cell[1], b.y);
        return .{ .x = x0, .y = y0, .width = x1 - x0, .height = p.app.cell[1] };
    }

    fn box(p: Pen, r: Rect, color: screens.Color) !void {
        try p.area.draw(.box, r, .{ .background = .{ .literal = try hex(p.a, color) } });
    }

    /// The same, but what is behind it stays visible.
    fn veil(p: Pen, r: Rect, v: screens.Color, part: f32) !void {
        const all = try std.fmt.allocPrint(p.a, "#{x:0>2}{x:0>2}{x:0>2}{x:0>2}", .{ v[0], v[1], v[2], @as(u8, @intFromFloat(255 * part)) });
        try p.area.draw(.box, r, .{ .background = .{ .literal = all } });
    }

    /// A line of the terminal's own text, over what the program shows.
    fn label(p: Pen, text: []const u8, col: usize, row: usize, back: screens.Color, front: screens.Color) !void {
        const n = std.unicode.utf8CountCodepoints(text) catch text.len;
        try p.fill(.{ .col = @intCast(col), .cols = @intCast(n), .color = back }, row, back);
        try p.write(&.{ .col = @intCast(col), .cols = @intCast(n), .color = front, .text = text, .bold = true }, row, front);
    }

    fn fill(p: Pen, s: screens.Span, row: usize, color: screens.Color) !void {
        try p.box(p.cellBox(s.col, row, s.cols), color);
    }

    fn write(p: Pen, run: *const screens.Run, row: usize, color: screens.Color) !void {
        const r = p.cellBox(run.col, row, run.cols);
        if (run.drawn != 0) return p.character(run.drawn, r, color);
        // The rows are read again before this frame is gone.
        try p.area.draw(.text, .{ .x = p.app.config.padding[0] + @as(f32, @floatFromInt(run.col)) * p.app.cell[0], .y = r.y, .width = @as(f32, @floatFromInt(run.cols + 2)) * p.app.cell[0], .height = r.height }, .{
            .content = try p.a.dupe(u8, run.text),
            .face = if (run.bold) BOLD else FACE,
            .line_height = p.line_height,
            .italic = if (run.italic) true else null,
            .color = .{ .literal = try hex(p.a, color) },
        });
    }

    fn line(p: Pen, l: screens.Line, row: usize) !void {
        const r = p.cellBox(l.span.col, row, l.span.cols);
        const thick = @max(1, @round(p.size / 14 * p.app.scale)) / p.app.scale;
        const y = switch (l.kind) {
            .under => r.height - 2 * thick,
            .twice => r.height - 3 * thick,
            .through => p.snap(r.height * 0.55, 0),
            .over => 0,
        };
        try p.box(.{ .x = r.x, .y = r.y + y, .width = r.width, .height = thick }, l.span.color);
        if (l.kind == .twice) try p.box(.{ .x = r.x, .y = r.y + y + 2 * thick, .width = r.width, .height = thick }, l.span.color);
    }

    fn character(p: Pen, letter: u21, r: Rect, color: screens.Color) !void {
        if (screens.boxes.block(letter)) |part| {
            var e: [4]f32 = undefined;
            for (&e, part, 0..) |*to, v, i| to.* = p.snap(@as(f32, @floatFromInt(v)) / 8 * (if (i % 2 == 0) r.width else r.height), 0);
            return p.box(.{ .x = r.x + e[0], .y = r.y + e[1], .width = e[2] - e[0], .height = e[3] - e[1] }, color);
        }
        const arms = screens.boxes.arms(letter).?;
        const light = @max(1, @round(p.size / 14 * p.app.scale)) / p.app.scale;
        const x = p.snap((r.width - light) / 2, 0);
        const y = p.snap((r.height - light) / 2, 0);
        for (arms, 0..) |arm, i| {
            if (arm == 0) continue;
            const thick = if (arm == 2) 2 * light else light;
            try p.box(switch (i) {
                0 => .{ .x = r.x + x, .y = r.y, .width = thick, .height = y + thick },
                1 => .{ .x = r.x + x, .y = r.y + y, .width = r.width - x, .height = thick },
                2 => .{ .x = r.x + x, .y = r.y + y, .width = thick, .height = r.height - y },
                else => .{ .x = r.x, .y = r.y + y, .width = x + thick, .height = thick },
            }, color);
        }
    }

    fn cursor(p: Pen, screen: *const Screen, x: u16, active: bool) !void {
        const c = screens.c;
        const cur = &screen.cursor;
        const y = cur.viewport_y;
        const color = if (screen.colors.cursor_has_value) screens.color(screen.colors.cursor) else screens.color(screen.colors.foreground);
        // Over a wide character it is as wide.
        const under: ?*const screens.Run = for (screen.rows.items[y].runs.items) |*run| {
            if (x >= run.col and x < run.col + run.cols) break run;
        } else null;
        const r = p.cellBox(x, y, if (cur.wide_tail) 2 else 1);
        const thick = @max(1, @round(p.size / 9 * p.app.scale)) / p.app.scale;
        const style = if (active) @as(c_int, @intCast(cur.visual_style)) else c.GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW;
        switch (style) {
            c.GHOSTTY_CURSOR_STYLE_BAR => try p.box(.{ .x = r.x, .y = r.y, .width = thick, .height = r.height }, color),
            c.GHOSTTY_CURSOR_STYLE_UNDERLINE => try p.box(.{ .x = r.x, .y = r.y + r.height - thick, .width = r.width, .height = thick }, color),
            c.GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW => try p.area.draw(.box, r, .{ .border = .{ .width = .{ .uniform = 1 }, .color = .{ .literal = try hex(p.a, color) } } }),
            else => {
                try p.box(r, color);
                const run = under orelse return;
                const plain = run.drawn == 0 and run.text.len == run.cols;
                const one: screens.Run = .{ .col = x, .cols = 1, .color = run.color, .text = if (plain) run.text[x - run.col ..][0..1] else run.text, .drawn = run.drawn, .bold = run.bold, .italic = run.italic };
                try p.write(&one, y, if (p.theme.cursor_text) |v| v else screens.color(screen.colors.background));
            },
        }
    }
};

fn firstOf(text: []const u8) u21 {
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return 0;
    return std.unicode.utf8Decode(text[0..@min(len, text.len)]) catch 0;
}

pub fn hex(a: std.mem.Allocator, v: screens.Color) ![]const u8 {
    return std.fmt.allocPrint(a, "#{x:0>2}{x:0>2}{x:0>2}", .{ v[0], v[1], v[2] });
}
