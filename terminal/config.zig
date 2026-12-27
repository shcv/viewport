//! The settings, `~/.config/viewport/terminal.conf`: lines of `name = value`.
//! Names and values are those of Ghostty, for what this terminal has, and its
//! themes can be used. What is wrong is said, and the rest still counts.
const std = @import("std");
const actions = @import("actions.zig");
const Color = [3]u8;

pub const Theme = struct {
    fg: Color,
    bg: Color,
    cursor: ?Color = null,
    cursor_text: ?Color = null,
    selection: Color,
    palette: [256]?Color = @splat(null),

    pub const dark: Theme = .{ .fg = .{ 216, 220, 228 }, .bg = .{ 22, 24, 29 }, .selection = .{ 58, 82, 128 } };
    pub const light: Theme = .{ .fg = .{ 36, 41, 47 }, .bg = .{ 255, 255, 255 }, .selection = .{ 173, 207, 255 }, .palette = light_palette };

    const light_palette = blk: {
        var p: [256]?Color = @splat(null);
        for ([16]Color{
            .{ 36, 41, 47 },  .{ 190, 30, 45 }, .{ 17, 110, 50 }, .{ 135, 90, 0 }, .{ 9, 90, 190 },  .{ 125, 65, 185 }, .{ 15, 115, 125 }, .{ 110, 118, 129 },
            .{ 87, 96, 106 }, .{ 160, 20, 35 }, .{ 20, 90, 40 },  .{ 110, 70, 0 }, .{ 20, 70, 160 }, .{ 100, 50, 160 }, .{ 20, 95, 105 },  .{ 140, 149, 159 },
        }, 0..) |c, i| p[i] = c;
        break :blk p;
    };
};

pub const Bind = struct { keys: []const u8, action: ?actions.Action };

pub const Config = struct {
    arena: std.mem.Allocator,
    font_family: ?[]const u8 = null,
    font_family_bold: ?[]const u8 = null,
    font_size: f32 = 14,
    cell_height: f32 = 1.3,
    dark: Theme = .dark,
    light: Theme = .light,
    is_dark: bool = true,
    minimum_contrast: f32 = 1,
    cursor_style: Cursor = .block,
    cursor_blink: bool = true,
    scrollback: usize = 20 << 20,
    image_storage: u64 = 128 << 20,
    /// Also puts it on the clipboard.
    copy_on_select: enum { false, true, clipboard } = .true,
    clipboard_write: enum { ask, allow, deny } = .ask,
    paste_protection: bool = true,
    middle_click: enum { @"primary-paste", ignore } = .@"primary-paste",
    confirm_close: bool = true,
    padding: [2]f32 = .{ 6, 6 },
    dimmed: f32 = 0.7,
    focus_follows_mouse: bool = false,
    hide_mouse: bool = false,
    scroll_speed: f32 = 1,
    scrollbar: enum { system, never } = .system,
    shell_integration: bool = true,
    notifications: bool = true,
    notify_finish: enum { never, unfocused, always } = .never,
    /// In seconds.
    notify_after: f64 = 5,
    inherit_folder: bool = true,
    working_directory: ?[]const u8 = null,
    command: ?[]const u8 = null,
    /// The name of a time zone. Null is the system's.
    time_zone: ?[]const u8 = null,
    twelve_hours: bool = false,
    binds: std.ArrayList(Bind) = .empty,
    problems: std.ArrayList([]const u8) = .empty,

    pub const Cursor = enum { block, bar, underline, block_hollow };

    pub fn theme(c: *const Config, dark: bool) *const Theme {
        return if (dark) &c.dark else &c.light;
    }

    /// The keys for an action: the user's, or else the usual ones that the
    /// user did not give to something else.
    pub fn keysFor(c: *const Config, a: std.mem.Allocator, action: actions.Action) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (c.binds.items) |b| if (b.action == action) try out.append(a, b.keys);
        for (actions.info.get(action).keys) |keys| {
            for (c.binds.items) |b| {
                if (std.ascii.eqlIgnoreCase(b.keys, keys)) break;
            } else try out.append(a, keys);
        }
        return out.items;
    }

    fn problem(c: *Config, comptime format: []const u8, args: anytype) void {
        c.problems.append(c.arena, std.fmt.allocPrint(c.arena, format, args) catch return) catch {};
    }

    pub fn load(a: std.mem.Allocator, io: std.Io, file: []const u8) Config {
        var c: Config = .{ .arena = a };
        const data = std.Io.Dir.cwd().readFileAlloc(io, file, a, .limited(1 << 20)) catch |err| {
            if (err != error.FileNotFound) c.problem("The settings cannot be read ({t}).", .{err});
            return c;
        };
        // Themes first, since single colors go before them wherever they are.
        var lines: Lines = .{ .rest = data };
        while (lines.next()) |l| if (std.mem.eql(u8, l.name, "theme")) c.themes(io, l.value);
        lines = .{ .rest = data };
        while (lines.next()) |l| if (!std.mem.eql(u8, l.name, "theme")) c.set(l) catch |err| switch (err) {
            error.Unknown => c.problem("Line {d}: \"{s}\" is not a setting here.", .{ l.number, l.name }),
            else => c.problem("Line {d}: \"{s}\" cannot be \"{s}\".", .{ l.number, l.name, l.value }),
        };
        return c;
    }

    fn themes(c: *Config, io: std.Io, value: []const u8) void {
        var parts = std.mem.splitScalar(u8, value, ',');
        while (parts.next()) |raw| {
            const part = std.mem.trim(u8, raw, " ");
            const one = std.mem.startsWith(u8, part, "light:") or std.mem.startsWith(u8, part, "dark:");
            const light = std.mem.startsWith(u8, part, "light:");
            const name = std.mem.trim(u8, if (one) part[std.mem.indexOfScalar(u8, part, ':').? + 1 ..] else part, " ");
            const data = c.findTheme(io, name) orelse {
                c.problem("There is no theme \"{s}\".", .{name});
                continue;
            };
            var t: Theme = if (light) .light else .dark;
            t.palette = @splat(null);
            var lines: Lines = .{ .rest = data };
            while (lines.next()) |l| _ = setColor(&t, l) catch {};
            if (light or !one) c.light = t;
            if (!light) c.dark = t;
        }
    }

    fn findTheme(c: *Config, io: std.Io, name: []const u8) ?[]const u8 {
        const home = if (std.c.getenv("HOME")) |h| std.mem.span(h) else "";
        const config = if (std.c.getenv("XDG_CONFIG_HOME")) |h| std.mem.span(h) else std.fmt.allocPrint(c.arena, "{s}/.config", .{home}) catch return null;
        const inside = std.mem.indexOfScalar(u8, name, '/') == null;
        const places: []const []const u8 = if (!inside) &.{""} else &.{ config, "/usr/share", "/usr/local/share" };
        for (places) |p| for ([_][]const u8{ "viewport/themes/", "ghostty/themes/" }) |dir| {
            const file = if (inside) std.fmt.allocPrint(c.arena, "{s}/{s}{s}", .{ p, dir, name }) catch return null else name;
            return std.Io.Dir.cwd().readFileAlloc(io, file, c.arena, .limited(1 << 16)) catch continue;
        };
        return null;
    }

    fn setColor(t: *Theme, l: Line) !bool {
        const v = l.value;
        if (std.mem.eql(u8, l.name, "palette")) {
            const at = std.mem.indexOfScalar(u8, v, '=') orelse return error.Invalid;
            t.palette[try std.fmt.parseInt(u8, std.mem.trim(u8, v[0..at], " "), 0)] = try color(v[at + 1 ..]);
            return true;
        }
        inline for (.{ .{ "background", "bg" }, .{ "foreground", "fg" }, .{ "cursor-color", "cursor" }, .{ "cursor-text", "cursor_text" }, .{ "selection-background", "selection" } }) |f| {
            if (std.mem.eql(u8, l.name, f[0])) {
                @field(t, f[1]) = try color(v);
                return true;
            }
        }
        return false;
    }

    fn set(c: *Config, l: Line) !void {
        const v = l.value;
        if (try setColor(&c.dark, l)) {
            _ = try setColor(&c.light, l);
            return;
        }
        const Name = enum { @"font-family", @"font-family-bold", @"font-size", @"adjust-cell-height", @"window-theme", @"minimum-contrast", @"cursor-style", @"cursor-style-blink", @"scrollback-limit", @"image-storage-limit", @"copy-on-select", @"clipboard-write", @"clipboard-paste-protection", @"middle-click-action", @"confirm-close-surface", @"window-padding-x", @"window-padding-y", @"unfocused-split-opacity", @"focus-follows-mouse", @"mouse-hide-while-typing", @"mouse-scroll-multiplier", scrollbar, @"shell-integration", @"desktop-notifications", @"notify-on-command-finish", @"notify-on-command-finish-after", @"window-inherit-working-directory", @"working-directory", @"time-zone", @"time-format", command, keybind };
        switch (std.meta.stringToEnum(Name, l.name) orelse return error.Unknown) {
            .@"font-family" => c.font_family = try c.arena.dupe(u8, v),
            .@"font-family-bold" => c.font_family_bold = try c.arena.dupe(u8, v),
            .@"font-size" => c.font_size = try within(v, 5, 100),
            .@"adjust-cell-height" => {
                if (!std.mem.endsWith(u8, v, "%")) return error.Invalid;
                c.cell_height = 1.3 * (1 + try within(v[0 .. v.len - 1], -50, 200) / 100);
            },
            .@"window-theme" => c.is_dark = if (std.mem.eql(u8, v, "light")) false else if (std.mem.eql(u8, v, "dark")) true else return error.Invalid,
            .@"minimum-contrast" => c.minimum_contrast = try within(v, 1, 21),
            .@"cursor-style" => c.cursor_style = try choice(Cursor, v),
            .@"cursor-style-blink" => c.cursor_blink = try yes(v),
            .@"scrollback-limit" => c.scrollback = try std.fmt.parseInt(usize, v, 0),
            .@"image-storage-limit" => c.image_storage = try std.fmt.parseInt(u32, v, 0),
            .@"copy-on-select" => c.copy_on_select = try choice(@TypeOf(c.copy_on_select), v),
            .@"clipboard-write" => c.clipboard_write = try choice(@TypeOf(c.clipboard_write), v),
            .@"clipboard-paste-protection" => c.paste_protection = try yes(v),
            .@"middle-click-action" => c.middle_click = try choice(@TypeOf(c.middle_click), v),
            .@"confirm-close-surface" => c.confirm_close = try yes(v),
            .@"window-padding-x" => c.padding[0] = try within(v, 0, 200),
            .@"window-padding-y" => c.padding[1] = try within(v, 0, 200),
            .@"unfocused-split-opacity" => c.dimmed = try within(v, 0.15, 1),
            .@"focus-follows-mouse" => c.focus_follows_mouse = try yes(v),
            .@"mouse-hide-while-typing" => c.hide_mouse = try yes(v),
            .@"mouse-scroll-multiplier" => c.scroll_speed = try within(v, 0.01, 100),
            .scrollbar => c.scrollbar = try choice(@TypeOf(c.scrollbar), v),
            .@"shell-integration" => c.shell_integration = !std.mem.eql(u8, v, "none"),
            .@"desktop-notifications" => c.notifications = try yes(v),
            .@"notify-on-command-finish" => c.notify_finish = try choice(@TypeOf(c.notify_finish), v),
            .@"notify-on-command-finish-after" => c.notify_after = try within(if (std.mem.endsWith(u8, v, "s")) v[0 .. v.len - 1] else v, 0, 1e6),
            .@"window-inherit-working-directory" => c.inherit_folder = try yes(v),
            .@"working-directory" => c.working_directory = try c.arena.dupe(u8, v),
            .@"time-zone" => c.time_zone = try c.arena.dupe(u8, v),
            .@"time-format" => c.twelve_hours = if (std.mem.eql(u8, v, "12h")) true else if (std.mem.eql(u8, v, "24h")) false else return error.Invalid,
            .command => c.command = try c.arena.dupe(u8, v),
            .keybind => try c.bind(v),
        }
    }

    fn bind(c: *Config, v: []const u8) !void {
        // The keys may be "ctrl+=" themselves.
        var at: usize = 0;
        while (true) : (at += 1) {
            at = std.mem.indexOfScalarPos(u8, v, at, '=') orelse return error.Invalid;
            if (at > 0 and v[at - 1] != '+') break;
        }
        const name = std.mem.trim(u8, v[at + 1 ..], " ");
        const off = std.mem.eql(u8, name, "unbind") or std.mem.eql(u8, name, "ignore");
        const action = if (off) null else actions.named(name) orelse return error.Invalid;
        const keys = try written(c.arena, std.mem.trim(u8, v[0..at], " "));
        for (c.binds.items, 0..) |b, i| if (std.ascii.eqlIgnoreCase(b.keys, keys)) {
            _ = c.binds.orderedRemove(i);
            break;
        };
        try c.binds.append(c.arena, .{ .keys = keys, .action = action });
    }
};

/// Ghostty's names for keys as ours.
fn written(a: std.mem.Allocator, keys: []const u8) ![]const u8 {
    const names = std.StaticStringMapWithEql([]const u8, std.ascii.eqlIgnoreCase).initComptime(.{
        .{ "super", "cmd" },            .{ "command", "cmd" },            .{ "control", "ctrl" },     .{ "opt", "alt" },
        .{ "enter", "Enter" },          .{ "tab", "Tab" },                .{ "escape", "Escape" },    .{ "backspace", "Backspace" },
        .{ "delete", "Delete" },        .{ "insert", "Insert" },          .{ "home", "Home" },        .{ "end", "End" },
        .{ "page_up", "PageUp" },       .{ "page_down", "PageDown" },     .{ "up", "ArrowUp" },       .{ "down", "ArrowDown" },
        .{ "left", "ArrowLeft" },       .{ "right", "ArrowRight" },       .{ "arrow_up", "ArrowUp" }, .{ "arrow_down", "ArrowDown" },
        .{ "arrow_left", "ArrowLeft" }, .{ "arrow_right", "ArrowRight" }, .{ "comma", "," },          .{ "period", "." },
        .{ "equal", "=" },              .{ "minus", "-" },                .{ "plus", "+" },           .{ "slash", "/" },
        .{ "bracket_left", "[" },       .{ "bracket_right", "]" },        .{ "semicolon", ";" },      .{ "quote", "'" },
        .{ "backslash", "\\" },         .{ "backquote", "`" },
    });
    var out: std.ArrayList(u8) = .empty;
    var steps = std.mem.splitScalar(u8, keys, '>');
    while (steps.next()) |step| {
        if (out.items.len > 0) try out.append(a, ' ');
        var rest = step;
        while (rest.len > 0) {
            const end = if (rest.len > 1) std.mem.indexOfScalarPos(u8, rest, 1, '+') orelse rest.len else rest.len;
            const part = rest[0..end];
            const digit = std.ascii.startsWithIgnoreCase(part, "digit_") and part.len == 7;
            try out.appendSlice(a, if (digit) part[6..] else names.get(part) orelse part);
            if (end == rest.len) break;
            try out.append(a, '+');
            rest = rest[end + 1 ..];
        }
    }
    var buffer: [@import("viewport").ui.keys.MOST]@import("viewport").ui.keys.Press = undefined;
    _ = @import("viewport").ui.keys.sequence(out.items, .control, &buffer) catch return error.Invalid;
    return out.items;
}

const Line = struct { name: []const u8, value: []const u8, number: usize };

const Lines = struct {
    rest: []const u8,
    number: usize = 0,

    fn next(l: *Lines) ?Line {
        while (l.rest.len > 0) {
            const end = std.mem.indexOfScalar(u8, l.rest, '\n') orelse l.rest.len;
            const line = std.mem.trim(u8, l.rest[0..end], " \t\r");
            l.rest = l.rest[@min(l.rest.len, end + 1)..];
            l.number += 1;
            if (line.len == 0 or line[0] == '#') continue;
            const at = std.mem.indexOfScalar(u8, line, '=') orelse line.len;
            var value = std.mem.trim(u8, line[@min(line.len, at + 1)..], " \t");
            if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') value = value[1 .. value.len - 1];
            // An empty value means the usual one.
            if (value.len == 0 and at < line.len) continue;
            return .{ .name = std.mem.trim(u8, line[0..at], " \t"), .value = value, .number = l.number };
        }
        return null;
    }
};

fn color(text: []const u8) !Color {
    var s = std.mem.trim(u8, text, " ");
    if (s.len > 0 and s[0] == '#') s = s[1..];
    if (s.len == 3) return .{ 17 * try std.fmt.parseInt(u8, s[0..1], 16), 17 * try std.fmt.parseInt(u8, s[1..2], 16), 17 * try std.fmt.parseInt(u8, s[2..3], 16) };
    if (s.len != 6) return error.Invalid;
    return .{ try std.fmt.parseInt(u8, s[0..2], 16), try std.fmt.parseInt(u8, s[2..4], 16), try std.fmt.parseInt(u8, s[4..6], 16) };
}

fn within(s: []const u8, min: f32, max: f32) !f32 {
    const v = try std.fmt.parseFloat(f32, s);
    return if (v >= min and v <= max) v else error.Invalid;
}

fn yes(s: []const u8) !bool {
    return if (std.mem.eql(u8, s, "true")) true else if (std.mem.eql(u8, s, "false")) false else error.Invalid;
}

fn choice(comptime T: type, s: []const u8) !T {
    return std.meta.stringToEnum(T, s) orelse error.Invalid;
}

/// What a new settings file says.
pub const TEMPLATE =
    \\# Settings of the terminal, one "name = value" in each line. Most names are
    \\# Ghostty's. Read them again with Ctrl+Shift+F5.
    \\#
    \\# font-family = monospace
    \\# font-size = 14
    \\# theme = dark:Some Theme,light:Another
    \\# window-theme = dark
    \\# background = #16181d
    \\# cursor-style = block
    \\# copy-on-select = true
    \\# clipboard-write = ask
    \\# time-zone = Europe/Berlin
    \\# time-format = 12h
    \\# keybind = ctrl+shift+t=new_tab
    \\
;

test "settings, wrong ones, and keys" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var c: Config = .{ .arena = arena.allocator() };
    var lines: Lines = .{ .rest =
        \\# comment
        \\font-size = 12.5
        \\font-family = "Some Mono"
        \\background = #102030
        \\palette = 1=#f00
        \\cursor-style=bar
        \\copy-on-select = clipboard
        \\keybind = ctrl+shift+equal=increase_font_size:2
        \\keybind = ctrl+==new_tab
        \\keybind = ctrl+a>page_up=resize_split:up,10
        \\keybind = ctrl+shift+w=unbind
    };
    while (lines.next()) |l| try c.set(l);
    try t.expectEqual(12.5, c.font_size);
    try t.expectEqualStrings("Some Mono", c.font_family.?);
    try t.expectEqual(Color{ 16, 32, 48 }, c.light.bg);
    try t.expectEqual(Color{ 255, 0, 0 }, c.dark.palette[1].?);
    try t.expectEqual(.bar, c.cursor_style);
    try t.expectEqualStrings("ctrl+a PageUp", c.binds.items[2].keys);
    try t.expectEqual(.grow_up, c.binds.items[2].action.?);
    const a = arena.allocator();
    try t.expectEqual(0, (try c.keysFor(a, .close_surface)).len);
    try t.expectEqual(2, (try c.keysFor(a, .new_tab)).len);
    // "ctrl+=" went to something else, and "ctrl+shift+=" is there once.
    try t.expectEqual(2, (try c.keysFor(a, .larger)).len);
    try t.expectError(error.Unknown, c.set(.{ .name = "nothing", .value = "x", .number = 1 }));
    for ([_][2][]const u8{ .{ "font-size", "huge" }, .{ "keybind", "ctrl+x=nothing" }, .{ "keybind", "x" }, .{ "background", "red" }, .{ "cursor-style", "" } }) |bad| {
        if (c.set(.{ .name = bad[0], .value = bad[1], .number = 1 })) return error.Accepted else |_| {}
    }
}
