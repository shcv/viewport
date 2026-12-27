//! The terminal's window: a tab for each program. Everything around the
//! programs is made of Viewport's usual components.
const std = @import("std");
const vp = @import("viewport");
const Pty = @import("pty.zig").Pty;
const screens = @import("screen.zig");
const Screen = screens.Screen;
const Ui = vp.ui.Ui;
const w = vp.widgets;
const forms = vp.forms;
const Rect = vp.ComputedLayout;
const Mod = vp.types.Modifiers;
const Token = vp.slots.TokenSlot;

const DARK: screens.Theme = .{ .fg = .{ 216, 220, 228 }, .bg = .{ 22, 24, 29 } };
const LIGHT: screens.Theme = .{ .fg = .{ 36, 41, 47 }, .bg = .{ 255, 255, 255 } };
const PADDING = 6;
const WHEEL_ROW = 20;
pub const FACE = "terminal";
pub const BOLD = "terminal bold";

/// One program and its screen.
const Pane = struct {
    id: u64,
    pty: Pty,
    screen: *Screen,
    size: Pty.Size,
    /// A paste of several lines, which waits for the user.
    paste: ?[]const u8 = null,
    held: bool = false,
    /// Where the pointer was last, in cells.
    at: ?[2]u16 = null,
    node: u32 = 0,
    /// Where it is in the window.
    bounds: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },

    fn title(p: *const Pane) ?[]const u8 {
        const v = p.screen.title();
        return if (v.len > 0 and std.unicode.utf8ValidateSlice(v)) v else null;
    }
};

const Part = union(enum) {
    pane: *Pane,
    split: *Split,

    fn first(p: Part) *Pane {
        return switch (p) {
            .pane => |pane| pane,
            .split => |s| s.parts[0].first(),
        };
    }

    /// The place of this pane.
    fn find(p: *Part, pane: *const Pane) ?*Part {
        switch (p.*) {
            .pane => |own| return if (own == pane) p else null,
            .split => |s| return s.parts[0].find(pane) orelse s.parts[1].find(pane),
        }
    }

    /// Take a pane away and give its space to its neighbor, which is returned.
    fn remove(p: *Part, gpa: std.mem.Allocator, pane: *const Pane) ?*Pane {
        const s = switch (p.*) {
            .pane => return null,
            .split => |s| s,
        };
        for (&s.parts, 0..) |*part, i| {
            if (part.* == .pane and part.pane == pane) {
                p.* = s.parts[1 - i];
                gpa.destroy(s);
                return p.first();
            }
            if (part.remove(gpa, pane)) |near| return near;
        }
        return null;
    }
};

const Split = struct { id: u64, parts: [2]Part, percent: f32 = 50, stacked: bool };

const Tab = struct { root: Part, active: *Pane };

pub const App = struct {
    gpa: std.mem.Allocator,
    /// All programs, in every tab.
    panes: std.ArrayList(*Pane) = .empty,
    tabs: std.ArrayList(Tab) = .empty,
    current: usize = 0,
    next_id: u64 = 1,
    command: []const []const u8,
    wake: *const fn () callconv(.c) void,
    /// Asked for a font with this character, before it is first drawn.
    fonts: ?struct { context: *anyopaque, need: *const fn (*anyopaque, u21) void } = null,
    dark: bool = true,
    text_size: f32 = 14,
    /// Give the keyboard to the program once this is built.
    focus: bool = true,
    /// Done for this frame. An event can build it several times, and the focus
    /// only moves after the last one.
    asked: bool = false,
    /// Why the last tab could not be opened.
    problem: ?[]const u8 = null,
    /// The size of one character, in units and for this scale.
    cell: [2]f32 = .{ 8, 18 },
    scale: f32 = 1,

    pub fn deinit(app: *App) void {
        while (app.panes.items.len > 0) app.close(app.panes.items[0]);
        app.panes.deinit(app.gpa);
        app.tabs.deinit(app.gpa);
    }

    fn theme(app: *const App) screens.Theme {
        return if (app.dark) DARK else LIGHT;
    }

    /// The one that gets the keyboard.
    pub fn active(app: *const App) *Pane {
        return app.tabs.items[app.current].active;
    }

    /// Run the command once more: in a new tab, or beside or below this one.
    pub fn open(app: *App, where: enum { tab, beside, below }) !void {
        const pane = try app.gpa.create(Pane);
        errdefer app.gpa.destroy(pane);
        const size: Pty.Size = if (app.tabs.items.len > 0 and app.active().size.cols > 0) app.active().size else .{ .cols = 80, .rows = 24 };
        const screen = try Screen.create(app.gpa, size.cols, size.rows, app.theme());
        errdefer screen.destroy();
        const split: ?*Split = if (where == .tab) null else try app.gpa.create(Split);
        errdefer if (split) |s| app.gpa.destroy(s);
        try app.tabs.ensureUnusedCapacity(app.gpa, 1);
        try app.panes.ensureUnusedCapacity(app.gpa, 1);
        // The next layout tells it the real size.
        pane.* = .{ .id = app.next_id, .screen = screen, .size = .{ .cols = 0, .rows = 0 }, .pty = try .start(app.command, size, app.wake) };
        app.panes.appendAssumeCapacity(pane);
        if (split) |s| {
            const tab = &app.tabs.items[app.current];
            const place = tab.root.find(tab.active).?;
            s.* = .{ .id = app.next_id + 1, .parts = .{ place.*, .{ .pane = pane } }, .stacked = where == .below };
            place.* = .{ .split = s };
            tab.active = pane;
        } else {
            app.current = @min(app.current + 1, app.tabs.items.len);
            app.tabs.insertAssumeCapacity(app.current, .{ .root = .{ .pane = pane }, .active = pane });
        }
        app.next_id += 2;
        app.focus = true;
    }

    fn close(app: *App, pane: *Pane) void {
        for (app.tabs.items, 0..) |*tab, i| {
            if (tab.root == .pane and tab.root.pane == pane) {
                _ = app.tabs.orderedRemove(i);
                if (app.current > i or app.current >= app.tabs.items.len) app.current -|= 1;
                break;
            }
            if (tab.root.remove(app.gpa, pane)) |near| {
                if (tab.active == pane) tab.active = near;
                break;
            }
        }
        for (app.panes.items, 0..) |each, i| if (each == pane) {
            _ = app.panes.orderedRemove(i);
            break;
        };
        app.focus = true;
        pane.pty.stop();
        pane.screen.destroy();
        if (pane.paste) |p| app.gpa.free(p);
        app.gpa.destroy(pane);
    }

    /// Take what the programs printed. Returns whether any is left.
    pub fn read(app: *App) bool {
        var i: usize = 0;
        while (i < app.panes.items.len) {
            const pane = app.panes.items[i];
            const data = pane.pty.take();
            defer pane.pty.free(data);
            pane.screen.feed(data);
            app.send(pane);
            if (pane.pty.over()) app.close(pane) else i += 1;
        }
        return app.panes.items.len > 0;
    }

    fn send(_: *App, pane: *Pane) void {
        const out = &pane.screen.out;
        if (out.items.len > 0) pane.pty.write(out.items);
        out.clearRetainingCapacity();
    }

    // ── The page ──────────────────────────────────────────────────────

    pub fn build(app: *App, ui: *Ui) !void {
        _ = ui.begin("terminal", .box, .{ .direction = .column, .flex = 1, .background = .token(Token.surface) });
        defer ui.end();
        app.asked = false;
        app.commands(ui);
        if (app.tabs.items.len == 0) {
            ui.close();
            return;
        }
        if (app.tabs.items.len > 1) try app.strip(ui);
        if (app.problem) |p| {
            const row = ui.begin("problem", .box, .{ .direction = .row, .@"align" = .center, .gap = 8, .padding = .{ .uniform = 6 } });
            row.props.role = .status;
            _ = w.text(ui, try std.fmt.allocPrint(ui.arena, "No new terminal: {s}", .{p}));
            if (w.button(ui, "dismiss", .{ .label = "Dismiss" })) app.problem = null;
            ui.end();
        }
        const tab = &app.tabs.items[app.current];
        try app.part(ui, tab, tab.root, 1);
        const pane = tab.active;
        if (pane.paste) |text| switch (forms.confirm(ui, "paste", .{ .title = "Paste several lines?", .message = "The program may run each line at once.", .ok = "Paste" })) {
            .none => {},
            .ok => {
                _ = try pane.screen.paste(text, true);
                app.forget(pane);
            },
            else => app.forget(pane),
        };
        app.send(pane);
    }

    fn part(app: *App, ui: *Ui, tab: *Tab, p: Part, flex: f32) !void {
        const s = switch (p) {
            .pane => |pane| return app.canvas(ui, tab, pane, flex),
            .split => |s| s,
        };
        const box = ui.begin(s.id, .box, .{});
        defer ui.end();
        ui.look(box).flex = flex;
        ui.look(box).direction = if (s.stacked) .column else .row;
        try app.part(ui, tab, s.parts[0], s.percent);
        if (w.splitter(ui, "divider", .{ .name = "Between terminals", .stacked = s.stacked, .percent = s.percent, .min = 10, .max = 90 })) |v| s.percent = v;
        try app.part(ui, tab, s.parts[1], 100 - s.percent);
    }

    fn canvas(app: *App, ui: *Ui, tab: *Tab, pane: *Pane, flex: f32) !void {
        const area = ui.add(pane.id, .canvas, .{ .role = .img, .interactive = .focusable, .cursor = .text, .flags = .{ .keys = true } });
        ui.look(area).flex = flex;
        ui.look(area).background = .{ .literal = try hex(ui.arena, screens.color(pane.screen.colors.background)) };
        area.props.name = if (pane.title()) |v| try ui.arena.dupe(u8, v) else "Terminal";
        area.props.description = try pane.screen.words(ui.arena);
        pane.node = area.id;
        if (app.focus) {
            if (pane == tab.active) {
                ui.focus(area);
                app.asked = true;
            }
        } else if (ui.focused(area)) tab.active = pane;
        try app.input(ui, pane, area);
        app.send(pane);
    }

    fn forget(app: *App, pane: *Pane) void {
        app.gpa.free(pane.paste.?);
        pane.paste = null;
        app.focus = true;
    }

    fn openShown(app: *App, where: @typeInfo(@TypeOf(open)).@"fn".params[1].type.?) void {
        app.problem = null;
        app.open(where) catch |err| {
            app.problem = @errorName(err);
        };
    }

    fn commands(app: *App, ui: *Ui) void {
        const n = app.tabs.items.len;
        if (n == 0) return;
        if (ui.command("tab.new", "ctrl+shift+t")) app.openShown(.tab);
        if (ui.command("split.beside", "ctrl+shift+o")) app.openShown(.beside);
        if (ui.command("split.below", "ctrl+shift+e")) app.openShown(.below);
        if (ui.command("tab.next", "ctrl+Tab") or ui.command("tab.right", "ctrl+PageDown")) app.go((app.current + 1) % n);
        if (ui.command("tab.previous", "ctrl+shift+Tab") or ui.command("tab.left", "ctrl+PageUp")) app.go((app.current + n - 1) % n);
        inline for (.{ .{ "left", "ArrowLeft", -1, 0 }, .{ "right", "ArrowRight", 1, 0 }, .{ "up", "ArrowUp", 0, -1 }, .{ "down", "ArrowDown", 0, 1 } }) |d| {
            if (ui.command("split." ++ d[0], "ctrl+alt+" ++ d[1])) app.toward(d[2], d[3]);
        }
        const pane = app.active();
        if (ui.command("edit.copy", "ctrl+shift+c")) if (pane.screen.selected(ui.arena) catch null) |text| ui.copy(text);
        if (ui.command("edit.paste", "ctrl+shift+v")) ui.paste();
        if (ui.command("scroll.up", "shift+PageUp")) pane.screen.page(false);
        if (ui.command("scroll.down", "shift+PageDown")) pane.screen.page(true);
        if (ui.command("text.larger", "ctrl+=") or ui.command(null, "ctrl++")) app.text_size = @min(40, app.text_size + 1);
        if (ui.command("text.smaller", "ctrl+-")) app.text_size = @max(7, app.text_size - 1);
        if (ui.command("text.standard", "ctrl+0")) app.text_size = 14;
        if (ui.command("theme.other", "ctrl+shift+l")) {
            app.dark = !app.dark;
            for (app.panes.items) |each| each.screen.paint(app.theme()) catch {};
        }
        if (ui.command("terminal.close", "ctrl+shift+w")) app.close(pane);
    }

    fn go(app: *App, i: usize) void {
        app.current = i;
        app.focus = true;
    }

    /// To the closest terminal on this side.
    fn toward(app: *App, x: f32, y: f32) void {
        const tab = &app.tabs.items[app.current];
        const from = tab.active.bounds;
        var best: f32 = std.math.inf(f32);
        for (app.panes.items) |pane| {
            if (pane == tab.active or tab.root.find(pane) == null) continue;
            const b = pane.bounds;
            const dx = b.x + b.width / 2 - from.x - from.width / 2;
            const dy = b.y + b.height / 2 - from.y - from.height / 2;
            const ahead = if (x != 0) (if (x > 0) b.x - from.x - from.width else from.x - b.x - b.width) else if (y > 0) b.y - from.y - from.height else from.y - b.y - b.height;
            if (ahead < -1) continue;
            const far = ahead * 4 + @abs(if (x != 0) dy else dx);
            if (far < best) {
                best = far;
                tab.active = pane;
            }
        }
        app.focus = true;
    }

    fn strip(app: *App, ui: *Ui) !void {
        const labels = try ui.arena.alloc([]const u8, app.tabs.items.len);
        for (labels, app.tabs.items, 1..) |*label, tab, n| {
            const title = tab.active.title() orelse {
                label.* = try std.fmt.allocPrint(ui.arena, "Terminal {d}", .{n});
                continue;
            };
            var end = @min(title.len, 40);
            while (end < title.len and title[end] & 0xC0 == 0x80) end -= 1;
            label.* = try std.fmt.allocPrint(ui.arena, "{s}{s}", .{ title[0..end], if (end < title.len) "…" else "" });
        }
        if (w.tabs(ui, "tabs", "Terminals", labels, app.current)) |i| app.go(i);
    }

    fn cellAt(app: *const App, pane: *const Pane, p: [2]f32) [2]u16 {
        const x = std.math.clamp((p[0] - PADDING) / app.cell[0], 0, @as(f32, @floatFromInt(pane.size.cols -| 1)));
        const y = std.math.clamp((p[1] - PADDING) / app.cell[1], 0, @as(f32, @floatFromInt(pane.size.rows -| 1)));
        return .{ @intFromFloat(x), @intFromFloat(y) };
    }

    fn input(app: *App, ui: *Ui, pane: *Pane, area: *const vp.ui.Node) !void {
        const screen = pane.screen;
        if (ui.keystroke(area)) |k| {
            if (k.key.len > 0) {
                try screen.press(.{
                    .name = k.key,
                    .text = k.text,
                    .plain = k.plain,
                    .shift = k.modifiers & Mod.shift != 0,
                    .control = k.modifiers & Mod.control != 0,
                    .alt = k.modifiers & Mod.alt != 0,
                    .meta = k.modifiers & Mod.meta != 0,
                    .phase = switch (k.phase) {
                        .press => .press,
                        .repeat => .repeat,
                        .release => .release,
                    },
                });
            } else if (!k.pasted) {
                try screen.say(k.text);
            } else if (!try screen.paste(k.text, false)) {
                if (pane.paste) |old| app.gpa.free(old);
                pane.paste = null;
                pane.paste = try app.gpa.dupe(u8, k.text);
            }
        }
        const box = if (ui.host.frame) |*f| f.bounds(area.id) orelse return else return;
        const pointer = [2]f32{ ui.host.pointer[0] - box.x, ui.host.pointer[1] - box.y };
        const pixels = [2]f32{ @max(0, (pointer[0] - PADDING) * app.scale), @max(0, (pointer[1] - PADDING) * app.scale) };
        const at = app.cellAt(pane, pointer);
        if (ui.wheel(area)) |by| try screen.wheel(by[1] / WHEEL_ROW, pixels);
        // Shift leaves the pointer to the user, as in other terminals.
        const theirs = screen.watched() and ui.host.viewer.core.modifiers & Mod.shift == 0;
        const L = screens.c.GHOSTTY_MOUSE_BUTTON_LEFT;
        if (ui.dragged(area)) |_| {
            const moved = pane.at == null or pane.at.?[0] != at[0] or pane.at.?[1] != at[1];
            if (!pane.held) {
                pane.held = true;
                if (theirs) try screen.point(.press, L, pixels, true) else screen.select(at[0], at[1], ui.clicks());
            } else if (moved) {
                if (theirs) try screen.point(.motion, L, pixels, true) else screen.selectTo(at[0], at[1]);
            }
            pane.at = at;
        }
        if (pane.held and !ui.held(area)) {
            pane.held = false;
            if (theirs) try screen.point(.release, L, pixels, false);
        }
        if (theirs and !pane.held) if (ui.pointerIn(area)) |_| {
            if (pane.at == null or pane.at.?[0] != at[0] or pane.at.?[1] != at[1]) try screen.point(.motion, 0, pixels, false);
            pane.at = at;
        };
    }

    // ── Drawing, after the page is laid out ───────────────────────────

    pub fn draw(app: *App, host: *vp.ui.Host, scale: f32) !void {
        if (app.tabs.items.len == 0) return;
        if (app.asked) app.focus = false;
        const root = &app.tabs.items[app.current].root;
        for (app.panes.items) |pane| if (root.find(pane) != null) try app.drawPane(host, pane, scale);
    }

    fn drawPane(app: *App, host: *vp.ui.Host, pane: *Pane, scale: f32) !void {
        const screen = pane.screen;
        const frame = &host.frame.?;
        const area = vp.Surface.get(&frame.tree, pane.node) orelse return;
        pane.bounds = area.bounds;
        const stack = host.view.stack.?;
        const face = stack.faces.?.get(FACE);
        const plain: vp.text_stack.ShapeOptions = .{ .size = face.size, .family = face.family };
        const metrics = stack.measureLine("M" ** 16, plain);
        app.scale = scale;
        // Whole pixels up and down, so that lines and blocks meet.
        app.cell = .{ metrics.width / 16, @max(1, @round(face.size * 1.3 * scale)) / scale };
        const cols = @max(2, (area.bounds.width - 2 * PADDING) / app.cell[0]);
        const rows = @max(1, (area.bounds.height - 2 * PADDING) / app.cell[1]);
        const size: Pty.Size = .{ .cols = @intFromFloat(@min(cols, 1000)), .rows = @intFromFloat(@min(rows, 1000)), .width = @intFromFloat(@min(area.bounds.width * scale, 65535)), .height = @intFromFloat(@min(area.bounds.height * scale, 65535)) };
        if (!std.meta.eql(size, pane.size)) {
            pane.size = size;
            try screen.resize(size.cols, size.rows, .{ @intFromFloat(@max(1, @round(app.cell[0] * scale))), @intFromFloat(@max(1, app.cell[1] * scale)) });
            pane.pty.resize(size);
            app.send(pane);
        }
        try screen.update();

        const a = frame.arena;
        const pen: Pen = .{ .app = app, .area = area, .a = a, .line_height = app.cell[1] / face.size, .size = face.size };
        const accent: screens.Color = if (app.dark) .{ 58, 82, 128 } else .{ 173, 207, 255 };
        for (screen.rows.items, 0..) |*row, y| {
            for (row.backs.items) |s| try pen.fill(s, y, s.color);
            if (row.chosen) |r| try pen.fill(.{ .col = r[0], .cols = r[1] + 1 - r[0], .color = accent }, y, accent);
            for (row.runs.items) |*run| {
                if (app.fonts) |f| if (run.drawn == 0 and run.text[0] >= 0x80) f.need(f.context, firstOf(run.text));
                try pen.write(run, y, run.color);
            }
            for (row.lines.items) |l| try pen.line(l, y);
        }
        const cur = &screen.cursor;
        if (cur.viewport_has_value) {
            const x = cur.viewport_x - @intFromBool(cur.wide_tail);
            const at = pen.cellBox(x, cur.viewport_y, 1);
            const focused = host.viewer.core.focus_node == pane.node;
            if (focused) host.caret = .{ .x = area.bounds.x + at.x, .y = area.bounds.y + at.y, .width = at.width, .height = at.height };
            if (cur.visible) try pen.cursor(screen, x, focused);
        }
    }
};

const Pen = struct {
    app: *const App,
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
        const x0 = p.snap(PADDING + @as(f32, @floatFromInt(col)) * p.app.cell[0], b.x);
        const x1 = p.snap(PADDING + @as(f32, @floatFromInt(col + cols)) * p.app.cell[0], b.x);
        const y0 = p.snap(PADDING + @as(f32, @floatFromInt(row)) * p.app.cell[1], b.y);
        return .{ .x = x0, .y = y0, .width = x1 - x0, .height = p.app.cell[1] };
    }

    fn box(p: Pen, r: Rect, color: screens.Color) !void {
        try p.area.draw(.box, r, .{ .background = .{ .literal = try hex(p.a, color) } });
    }

    fn fill(p: Pen, s: screens.Span, row: usize, color: screens.Color) !void {
        try p.box(p.cellBox(s.col, row, s.cols), color);
    }

    fn write(p: Pen, run: *const screens.Run, row: usize, color: screens.Color) !void {
        const r = p.cellBox(run.col, row, run.cols);
        if (run.drawn != 0) return p.character(run.drawn, r, color);
        // The rows are read again before this frame is gone.
        try p.area.draw(.text, .{ .x = PADDING + @as(f32, @floatFromInt(run.col)) * p.app.cell[0], .y = r.y, .width = @as(f32, @floatFromInt(run.cols + 2)) * p.app.cell[0], .height = r.height }, .{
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
                try p.write(&one, y, screens.color(screen.colors.background));
            },
        }
    }
};

fn firstOf(text: []const u8) u21 {
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return 0;
    return std.unicode.utf8Decode(text[0..@min(len, text.len)]) catch 0;
}

fn hex(a: std.mem.Allocator, v: screens.Color) ![]const u8 {
    return std.fmt.allocPrint(a, "#{x:0>2}{x:0>2}{x:0>2}", .{ v[0], v[1], v[2] });
}
