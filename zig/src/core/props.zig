//! What several modules need of element properties, derived from the types.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Copy everything `v` points to.
pub fn clone(a: Allocator, v: anytype) Allocator.Error!@TypeOf(v) {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum", .void => return v,
        .optional => return if (v) |x| try clone(a, x) else null,
        .pointer => |p| {
            const out = try a.alloc(p.child, v.len);
            for (out, v) |*to, x| to.* = try clone(a, x);
            return out;
        },
        .array => {
            var out: T = undefined;
            for (&out, v) |*to, x| to.* = try clone(a, x);
            return out;
        },
        .@"struct" => |s| {
            var out: T = undefined;
            inline for (s.fields) |f| @field(out, f.name) = try clone(a, @field(v, f.name));
            return out;
        },
        .@"union" => switch (v) {
            inline else => |x, tag| return @unionInit(T, @tagName(tag), try clone(a, x)),
        },
        else => @compileError("cannot copy " ++ @typeName(T)),
    }
}

/// `min_width` is "minWidth" as a key.
pub fn camel(comptime name: []const u8) []const u8 {
    return comptime name: {
        var out: []const u8 = "";
        var up = false;
        for (name) |c| {
            if (c != '_') out = out ++ [_]u8{if (up) std.ascii.toUpper(c) else c};
            up = c == '_';
        }
        break :name out;
    };
}
