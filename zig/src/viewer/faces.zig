// faces.zig — Named text faces (specs/app-framework.md §10).
//
// The app says what a text is for ("heading"); this decides how it looks. For
// each property the first of these that sets it wins, looking at the face, then
// its parent, and so on:
//
//   1. the user's setting for that face by name
//   2. the user's general font, unless the face is exact
//   3. the app's face
//   4. the viewer's default
//
// "Exact" is a fact about a face, not a priority: it only means that general
// font settings pass it by. A user who names the face still replaces it.

const std = @import("std");
const types = @import("../core/types.zig");
const Allocator = std.mem.Allocator;

pub const Face = struct {
    name: []const u8,
    parent: ?[]const u8 = null,
    /// Preferred first.
    families: ?[]const []const u8 = null,
    size: ?f32 = null,
    line_height: ?f32 = null,
    weight: ?types.FontWeight = null,
    /// Another font would break it, as with icons.
    exact: bool = false,
};

pub const User = struct {
    /// Use this font for everything that is not exact.
    family: ?[]const u8 = null,
    /// Applies to every face, exact ones included.
    scale: f32 = 1,
    /// Settings for one face by name. `parent` and `exact` are ignored.
    faces: []const Face = &.{},
};

/// Which layer supplied a property, to show in settings.
pub const Layer = enum { user_face, user_general, app, viewer };

pub const Resolved = struct {
    /// The engine's font number.
    family: u32 = 0,
    size: f32 = DEFAULT_SIZE,
    line_height: ?f32 = null,
    line_height_from: Layer = .viewer,
    weight: types.FontWeight = .normal,
    family_from: Layer = .viewer,
    size_from: Layer = .viewer,
    weight_from: Layer = .viewer,
};

pub const DEFAULT_SIZE: f32 = 14;
/// Used by text that names no face, or an unknown one.
pub const BASE = "body";

/// Looks up a font by family name.
pub const Fonts = struct {
    context: *const anyopaque,
    find: *const fn (context: *const anyopaque, family: []const u8) ?u32,
};

pub const Table = struct {
    resolved: std.StringHashMapUnmanaged(Resolved) = .empty,
    base: Resolved = .{},
    scale: f32 = 1,

    pub const Error = Allocator.Error || error{ FaceLoop, UnknownParent, DuplicateFace };

    /// Resolves every face, so problems show here and not while drawing. Names
    /// are borrowed from `app`; `arena` owns the rest.
    pub fn build(arena: Allocator, app: []const Face, user: User, fonts: Fonts) Error!Table {
        const scale = if (std.math.isFinite(user.scale)) std.math.clamp(user.scale, 0.25, 8) else 1;
        var table: Table = .{ .scale = scale };
        table.base = try resolve(app, user, fonts, BASE, scale);
        for (app, 0..) |face, i| {
            if (find(app[0..i], face.name) != null) return error.DuplicateFace;
            try table.resolved.put(arena, face.name, try resolve(app, user, fonts, face.name, scale));
        }
        return table;
    }

    pub fn get(self: *const Table, name: ?[]const u8) Resolved {
        return self.resolved.get(name orelse return self.base) orelse self.base;
    }
};

fn find(faces: []const Face, name: []const u8) ?*const Face {
    for (faces) |*f| if (std.mem.eql(u8, f.name, name)) return f;
    return null;
}

fn firstFamily(fonts: Fonts, face: ?*const Face) ?u32 {
    const f = face orelse return null;
    for (f.families orelse return null) |name| {
        if (fonts.find(fonts.context, name)) |id| return id;
    }
    return null;
}

fn resolve(app: []const Face, user: User, fonts: Fonts, start: []const u8, scale: f32) Table.Error!Resolved {
    var out: Resolved = .{ .size = DEFAULT_SIZE * scale };
    var got_family = false;
    var got_size = false;
    var got_weight = false;
    // Set by the face that supplies the family, for the user's general font.
    var exact = false;
    var name = start;
    for (0..app.len + 1) |_| {
        const theirs = find(user.faces, name);
        const ours = find(app, name);
        if (!got_family) {
            if (firstFamily(fonts, theirs)) |id| {
                out.family = id;
                out.family_from = .user_face;
                got_family = true;
            } else if (ours) |f| {
                exact = exact or f.exact;
                if (firstFamily(fonts, f)) |id| {
                    out.family = id;
                    out.family_from = .app;
                    got_family = true;
                }
            }
        }
        inline for (.{ .{ theirs, Layer.user_face }, .{ ours, Layer.app } }) |layer| if (layer[0]) |f| {
            if (!got_size) if (f.size) |s| if (s > 0 and std.math.isFinite(s)) {
                out.size = s * scale;
                out.size_from = layer[1];
                got_size = true;
            };
            if (out.line_height == null) if (f.line_height) |v| if (v > 0 and std.math.isFinite(v)) {
                out.line_height = v;
                out.line_height_from = layer[1];
            };
            if (!got_weight) if (f.weight) |w| {
                out.weight = w;
                out.weight_from = layer[1];
                got_weight = true;
            };
        };
        const parent = (ours orelse break).parent orelse break;
        if (find(app, parent) == null) return error.UnknownParent;
        name = parent;
    } else return error.FaceLoop;
    if (out.family_from != .user_face and !exact) {
        if (user.family) |family| if (fonts.find(fonts.context, family)) |id| {
            out.family = id;
            out.family_from = .user_general;
        };
    }
    return out;
}

// ── Tests ──────────────────────────────────────────────────────────

const testing = std.testing;

fn testFind(_: *const anyopaque, family: []const u8) ?u32 {
    const names = [_][]const u8{ "Inter", "Mono", "Icons", "Comic" };
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, family)) return @intCast(i);
    return null;
}
const test_fonts: Fonts = .{ .context = &{}, .find = testFind };

const app_faces = [_]Face{
    .{ .name = "body", .families = &.{"Inter"} },
    .{ .name = "heading", .parent = "body", .size = 20, .weight = .bold },
    .{ .name = "code", .parent = "body", .families = &.{ "Missing", "Mono" } },
    .{ .name = "icon", .families = &.{"Icons"}, .exact = true },
};

fn testTable(arena: *std.heap.ArenaAllocator, user: User) !Table {
    return Table.build(arena.allocator(), &app_faces, user, test_fonts);
}

test "faces inherit, and skip fonts that are missing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try testTable(&arena, .{});
    try testing.expectEqual(Resolved{ .family_from = .app, .size = 20, .weight = .bold, .size_from = .app, .weight_from = .app }, t.get("heading"));
    try testing.expectEqual(@as(u32, 1), t.get("code").family);
    try testing.expectEqual(@as(f32, 14), t.get("code").size);
    try testing.expectEqual(t.get("body"), t.get(null));
    try testing.expectEqual(t.get("body"), t.get("no such face"));
}

test "the user's general font skips exact faces, but their size applies" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try testTable(&arena, .{ .family = "Comic", .scale = 1.5 });
    try testing.expectEqual(@as(u32, 3), t.get("body").family);
    try testing.expectEqual(@as(u32, 3), t.get("code").family);
    try testing.expectEqual(Layer.user_general, t.get("code").family_from);
    try testing.expectEqual(@as(u32, 2), t.get("icon").family);
    try testing.expectEqual(@as(f32, 30), t.get("heading").size);
    try testing.expectEqual(@as(f32, 21), t.get("icon").size);
}

test "a user who names a face replaces it, exact or not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try testTable(&arena, .{ .family = "Comic", .faces = &.{
        .{ .name = "icon", .families = &.{"Mono"} },
        .{ .name = "heading", .weight = .normal },
    } });
    try testing.expectEqual(@as(u32, 1), t.get("icon").family);
    try testing.expectEqual(Layer.user_face, t.get("icon").family_from);
    try testing.expectEqual(.normal, t.get("heading").weight);
    try testing.expectEqual(@as(f32, 20), t.get("heading").size);
    try testing.expectEqual(@as(u32, 3), t.get("heading").family);
}

test "a missing user font changes nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const t = try testTable(&arena, .{ .family = "Missing" });
    try testing.expectEqual(@as(u32, 1), t.get("code").family);
}

test "bad tables are refused when built" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.FaceLoop, Table.build(a, &.{ .{ .name = "a", .parent = "b" }, .{ .name = "b", .parent = "a" } }, .{}, test_fonts));
    try testing.expectError(error.UnknownParent, Table.build(a, &.{.{ .name = "a", .parent = "b" }}, .{}, test_fonts));
    try testing.expectError(error.DuplicateFace, Table.build(a, &.{ .{ .name = "a" }, .{ .name = "a" } }, .{}, test_fonts));
}
