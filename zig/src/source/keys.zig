//! Which keys do what (specs/app-framework.md §10).
//!
//! Components name their commands and suggest keys for them, side by side:
//! `.action = "file.save", .shortcut = "mod+s"`. A `Keymap` changes that for the
//! user, as data, without the components knowing.
//!
//! Keys are written as "mod+shift+z", "Delete" or "?". Several with spaces
//! between them, such as "ctrl+x ctrl+s", are pressed one after the other.
//! "mod" is the main modifier: Control, unless the viewer or the user says
//! Command. "ctrl", "cmd", "alt" and "shift" are always those keys.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Modifiers = @import("../core/types.zig").Modifiers;

/// The modifier that "mod" stands for.
pub const Main = enum { control, command };

/// One key with the modifiers held.
pub const Press = struct {
    key: []const u8,
    modifiers: u32 = 0,
    /// What the key types without any modifiers, if the viewer knows.
    plain: u21 = 0,
};

/// The most keys in a row.
pub const MOST = 4;

const WATCHED: u32 = Modifiers.control | Modifiers.meta | Modifiers.alt | Modifiers.shift;

pub const Binding = struct {
    keys: []const u8,
    /// The `action` of an element, or a name that `Ui.command` or `Ui.asked`
    /// looks for. Empty: these keys do nothing, also not what a component
    /// suggested them for.
    command: []const u8 = "",
};

/// Changes a key before anything sees it.
pub const Translate = *const fn (Press) Press;

pub const Keymap = struct {
    /// The first that has the keys wins, so put the user's own first. They
    /// come before what components suggest. A command keeps its suggested
    /// keys too, unless a layer uses those for something else.
    layers: []const []const Binding = &.{},
    /// In this order. None by default.
    translate: []const Translate = &.{},
    /// Null leaves it to the viewer, which knows the system's conventions.
    main: ?Main = null,

    pub fn translated(self: Keymap, press: Press) Press {
        var p = press;
        for (self.translate) |change| p = change(p);
        return p;
    }

    pub const Found = union(enum) {
        nothing,
        /// Some longer sequence begins like this.
        more,
        command: []const u8,
    };

    pub fn find(self: Keymap, pressed: []const Press, main: Main) Found {
        var more = false;
        for (self.layers) |layer| for (layer) |b| switch (compare(b.keys, pressed, main) orelse continue) {
            .no => {},
            .begins => more = true,
            .same => return if (more) .more else .{ .command = b.command },
        };
        return if (more) .more else .nothing;
    }

    /// The keys to show for a command, or null if it has none left.
    pub fn keysFor(self: Keymap, command: ?[]const u8, suggested: ?[]const u8, main: Main) ?[]const u8 {
        if (command) |name| for (self.layers, 0..) |layer, i| for (layer) |b| {
            if (std.mem.eql(u8, b.command, name) and !taken(self.layers[0..i], b.keys, main)) return b.keys;
        };
        const keys = suggested orelse return null;
        return if (taken(self.layers, keys, main)) null else keys;
    }

    /// Whether components may still use these keys.
    pub fn free(self: Keymap, keys: []const u8, main: Main) bool {
        return !taken(self.layers, keys, main);
    }

    fn taken(layers: []const []const Binding, keys: []const u8, main: Main) bool {
        if (layers.len == 0) return false;
        var buffer: [MOST]Press = undefined;
        const pressed = sequence(keys, main, &buffer) catch return false;
        for (layers) |layer| for (layer) |b| {
            if (compare(b.keys, pressed, main) == .same) return true;
        };
        return false;
    }
};

/// Read keys as they are written.
pub fn sequence(keys: []const u8, main: Main, buffer: *[MOST]Press) error{InvalidShortcut}![]const Press {
    var n: usize = 0;
    var parts = std.mem.tokenizeScalar(u8, keys, ' ');
    while (parts.next()) |part| : (n += 1) {
        if (n == MOST) return error.InvalidShortcut;
        buffer[n] = try chord(part, main);
    }
    return if (n == 0) error.InvalidShortcut else buffer[0..n];
}

fn chord(part: []const u8, main: Main) error{InvalidShortcut}!Press {
    var out: Press = .{ .key = part };
    while (std.mem.indexOfScalar(u8, out.key[0 .. out.key.len - 1], '+')) |i| {
        const name = std.meta.stringToEnum(enum { mod, ctrl, control, cmd, meta, alt, option, shift }, lower(out.key[0..i]) orelse return error.InvalidShortcut) orelse return error.InvalidShortcut;
        out.modifiers |= switch (name) {
            .mod => if (main == .command) Modifiers.meta else Modifiers.control,
            .ctrl, .control => Modifiers.control,
            .cmd, .meta => Modifiers.meta,
            .alt, .option => Modifiers.alt,
            .shift => Modifiers.shift,
        };
        out.key = out.key[i + 1 ..];
    }
    return out;
}

fn lower(word: []const u8) ?[]const u8 {
    const names = [_][]const u8{ "mod", "ctrl", "control", "cmd", "meta", "alt", "option", "shift" };
    return for (names) |name| {
        if (std.ascii.eqlIgnoreCase(name, word)) break name;
    } else null;
}

/// How `pressed` relates to keys as they are written. Null if those are wrong.
pub fn compare(keys: []const u8, pressed: []const Press, main: Main) ?enum { no, begins, same } {
    var buffer: [MOST]Press = undefined;
    const want = sequence(keys, main, &buffer) catch return null;
    if (pressed.len == 0 or pressed.len > want.len) return .no;
    for (want[0..pressed.len], pressed) |w, p| if (!matches(w, p)) return .no;
    return if (pressed.len == want.len) .same else .begins;
}

fn matches(want: Press, got: Press) bool {
    const a = plain(want.key);
    // "ctrl+shift+[" is the key with "[" on it, whatever Shift makes of it.
    if (a.len == 1 and want.modifiers & Modifiers.shift != 0 and got.plain == std.ascii.toLower(a[0])) return want.modifiers & WATCHED == got.modifiers & WATCHED;
    if (!std.ascii.eqlIgnoreCase(a, plain(got.key))) return false;
    // Shift is how some keyboards make "?" at all.
    const sign = a.len == 1 and !std.ascii.isAlphanumeric(a[0]);
    const watched = if (sign) WATCHED & ~@as(u32, Modifiers.shift) else WATCHED;
    return want.modifiers & watched == got.modifiers & watched;
}

fn plain(key: []const u8) []const u8 {
    return if (std.mem.eql(u8, key, " ")) "Space" else key;
}

/// It types something in a field.
pub fn types(press: Press) bool {
    if (press.modifiers & (Modifiers.control | Modifiers.meta | Modifiers.alt) != 0) return false;
    return (std.unicode.utf8CountCodepoints(press.key) catch return false) == 1;
}

/// Only a modifier, which is not a key of its own here.
pub fn modifierOnly(key: []const u8) bool {
    for ([_][]const u8{ "Shift", "Control", "Alt", "Meta", "AltGraph", "CapsLock", "Fn" }) |name| {
        if (std.ascii.eqlIgnoreCase(name, key)) return true;
    }
    return false;
}

/// A translator that makes two modifiers trade places:
/// `.translate = &.{keys.swap(Modifiers.control, Modifiers.meta)}`.
pub fn swap(comptime a: u32, comptime b: u32) Translate {
    return &struct {
        fn change(press: Press) Press {
            var p = press;
            p.modifiers &= ~(a | b);
            if (press.modifiers & a != 0) p.modifiers |= b;
            if (press.modifiers & b != 0) p.modifiers |= a;
            return p;
        }
    }.change;
}

/// Read a layer as a user would write it, one binding on a line, with the
/// command last and "-" for nothing:
///
///     # My keys
///     ctrl+x ctrl+s  file.save
///     mod+n          -
///
/// `line` is where the fault is. The result borrows `text`.
pub fn parse(arena: Allocator, text: []const u8, line: *usize) (Allocator.Error || error{InvalidShortcut})![]const Binding {
    var out: std.ArrayList(Binding) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    line.* = 0;
    while (lines.next()) |raw| {
        line.* += 1;
        const all = std.mem.trim(u8, raw, " \t\r");
        // "#" may be a key, so a comment has a line of its own.
        if (all.len == 0 or all[0] == '#' and (all.len == 1 or all[1] == ' ')) continue;
        const cut = std.mem.lastIndexOfAny(u8, all, " \t") orelse return error.InvalidShortcut;
        const keys = std.mem.trim(u8, all[0..cut], " \t");
        const command = all[cut + 1 ..];
        var buffer: [MOST]Press = undefined;
        _ = try sequence(keys, .control, &buffer);
        try out.append(arena, .{ .keys = keys, .command = if (std.mem.eql(u8, command, "-")) "" else command });
    }
    return out.items;
}

/// "mod+shift+z" as "Ctrl+Shift+Z", to show to people.
pub fn label(arena: Allocator, keys: []const u8, main: Main) ![]const u8 {
    var buffer: [MOST]Press = undefined;
    var out: std.ArrayList(u8) = .empty;
    const mac = main == .command;
    for (try sequence(keys, main, &buffer)) |p| {
        if (out.items.len > 0) try out.append(arena, ' ');
        const names = [_]struct { u32, []const u8 }{
            .{ Modifiers.control, "Ctrl+" },
            .{ Modifiers.alt, if (mac) "Option+" else "Alt+" },
            .{ Modifiers.shift, "Shift+" },
            .{ Modifiers.meta, if (mac) "Cmd+" else "Meta+" },
        };
        for (names) |n| if (p.modifiers & n[0] != 0) try out.appendSlice(arena, n[1]);
        try out.append(arena, std.ascii.toUpper(p.key[0]));
        try out.appendSlice(arena, p.key[1..]);
    }
    return out.items;
}

/// Whether the name of a key is one character, and so what it types.
pub fn single(name: []const u8) bool {
    return name.len > 0 and name.len == (std.unicode.utf8ByteSequenceLength(name[0]) catch return false);
}

test "keys as written, pressed and shown" {
    const t = std.testing;
    const M = Modifiers;
    try t.expectEqual(.same, compare("mod+shift+z", &.{.{ .key = "Z", .modifiers = M.control | M.shift }}, .control).?);
    try t.expectEqual(.no, compare("mod+z", &.{.{ .key = "z", .modifiers = M.meta }}, .control).?);
    try t.expectEqual(.same, compare("mod+z", &.{.{ .key = "z", .modifiers = M.meta }}, .command).?);
    try t.expectEqual(.same, compare("Ctrl++", &.{.{ .key = "+", .modifiers = M.control | M.shift }}, .command).?);
    try t.expectEqual(.same, compare("space", &.{.{ .key = " " }}, .control).?);
    const save = [_]Press{ .{ .key = "x", .modifiers = M.control }, .{ .key = "s", .modifiers = M.control } };
    try t.expectEqual(.begins, compare("ctrl+x ctrl+s", save[0..1], .control).?);
    try t.expectEqual(.same, compare("ctrl+x ctrl+s", &save, .control).?);
    for ([_][]const u8{ "", "hyper+x", "+x", "a b c d e" }) |bad| try t.expect(compare(bad, &save, .control) == null);

    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("Ctrl+Shift+Z", try label(a, "mod+shift+z", .control));
    try t.expectEqualStrings("Shift+Cmd+Z", try label(a, "mod+shift+z", .command));
    try t.expectEqualStrings("Ctrl++", try label(a, "mod++", .control));
    try t.expectEqualStrings("Ctrl+X S", try label(a, "ctrl+x s", .control));
}

test "keys that Shift turns into another sign" {
    const t = std.testing;
    const both = Modifiers.control | Modifiers.shift;
    const press: Press = .{ .key = "{", .modifiers = both, .plain = '[' };
    try t.expectEqual(.same, compare("ctrl+shift+[", &.{press}, .control).?);
    try t.expectEqual(.same, compare("ctrl+{", &.{press}, .control).?);
    try t.expectEqual(.no, compare("ctrl+[", &.{press}, .control).?);
    try t.expectEqual(.same, compare("ctrl+shift+2", &.{.{ .key = "\"", .modifiers = both, .plain = '2' }}, .control).?);
}

test "layers of a keymap" {
    const t = std.testing;
    const M = Modifiers;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var line: usize = 0;
    const user = try parse(arena.allocator(),
        \\# Mine
        \\ctrl+x ctrl+s   file.save
        \\ctrl+n   -
        \\# edit.comment
    , &line);
    try t.expectEqual(2, user.len);
    const app = [_]Binding{ .{ .keys = "ctrl+s", .command = "file.save" }, .{ .keys = "ctrl+n", .command = "file.new" } };
    const map: Keymap = .{ .layers = &.{ user, &app } };
    const c = struct {
        fn press(comptime key: []const u8) Press {
            return .{ .key = key, .modifiers = M.control };
        }
    }.press;
    try t.expect(map.find(&.{c("x")}, .control) == .more);
    try t.expectEqualStrings("file.save", map.find(&.{ c("x"), c("s") }, .control).command);
    try t.expectEqualStrings("file.save", map.find(&.{c("s")}, .control).command);
    try t.expectEqualStrings("", map.find(&.{c("n")}, .control).command);
    try t.expect(map.find(&.{c("q")}, .control) == .nothing);
    try t.expectEqualStrings("ctrl+x ctrl+s", map.keysFor("file.save", "mod+s", .control).?);
    // The user took its keys away, in the app's layer and as suggested.
    try t.expect(map.keysFor("file.new", "mod+n", .control) == null);
    try t.expectEqualStrings("mod+o", map.keysFor("file.open", "mod+o", .control).?);
    try t.expectError(error.InvalidShortcut, parse(arena.allocator(), "a b\n\nhyper+x go", &line));
    try t.expectEqual(3, line);
    const traded = (Keymap{ .translate = &.{swap(M.control, M.meta)} }).translated(.{ .key = "s", .modifiers = M.meta | M.shift });
    try t.expectEqual(M.control | M.shift, traded.modifiers);
}
