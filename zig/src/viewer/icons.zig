//! Small stroke icons in a 24-unit square. Alpha masks are rasterized at
//! the display scale and share the glyph atlas, independent of font choice.
const std = @import("std");
const Icon = @import("../core/types.zig").Icon;
const Point = [2]f32;
const Path = []const Point;
const paths = struct {
    const check = [_]Point{ .{ 5, 12 }, .{ 10, 17 }, .{ 19, 7 } };
    const roof = [_]Point{ .{ 2, 11 }, .{ 12, 3 }, .{ 22, 11 } };
    const horizontal = [_]Point{ .{ 4, 12 }, .{ 20, 12 } };
    const vertical = [_]Point{ .{ 12, 4 }, .{ 12, 20 } };
    const frame = [_]Point{ .{ 3, 4 }, .{ 21, 4 }, .{ 21, 20 }, .{ 3, 20 }, .{ 3, 4 } };
};

fn strokes(icon: Icon) []const Path {
    const h = &paths.horizontal;
    const v = &paths.vertical;
    const frame = &paths.frame;
    return switch (icon) {
        .check => &.{&paths.check},
        .chevron_down => &.{&.{ .{ 6, 9 }, .{ 12, 15 }, .{ 18, 9 } }},
        .chevron_right => &.{&.{ .{ 9, 6 }, .{ 15, 12 }, .{ 9, 18 } }},
        .plus => &.{ h, v },
        .minus => &.{h},
        .arrow_left => &.{ h, &.{ .{ 10, 6 }, .{ 4, 12 }, .{ 10, 18 } } },
        .arrow_right => &.{ h, &.{ .{ 14, 6 }, .{ 20, 12 }, .{ 14, 18 } } },
        .undo => &.{ &.{ .{ 9, 4 }, .{ 3, 10 }, .{ 9, 16 } }, &.{ .{ 3, 10 }, .{ 14, 10 }, .{ 18, 11 }, .{ 20, 14 }, .{ 21, 19 } } },
        .redo => &.{ &.{ .{ 15, 4 }, .{ 21, 10 }, .{ 15, 16 } }, &.{ .{ 21, 10 }, .{ 10, 10 }, .{ 6, 11 }, .{ 4, 14 }, .{ 3, 19 } } },
        .save => &.{ &.{ .{ 4, 3 }, .{ 17, 3 }, .{ 21, 7 }, .{ 21, 21 }, .{ 3, 21 }, .{ 3, 3 } }, &.{ .{ 8, 3 }, .{ 8, 9 }, .{ 15, 9 }, .{ 15, 3 } }, &.{ .{ 7, 21 }, .{ 7, 14 }, .{ 17, 14 }, .{ 17, 21 } } },
        .fit => &.{ &.{ .{ 3, 9 }, .{ 3, 3 }, .{ 9, 3 } }, &.{ .{ 15, 3 }, .{ 21, 3 }, .{ 21, 9 } }, &.{ .{ 3, 15 }, .{ 3, 21 }, .{ 9, 21 } }, &.{ .{ 15, 21 }, .{ 21, 21 }, .{ 21, 15 } } },
        .plan => &.{ frame, &.{ .{ 12, 4 }, .{ 12, 11 }, .{ 3, 11 } }, &.{ .{ 12, 16 }, .{ 12, 20 } }, &.{ .{ 17, 11 }, .{ 21, 11 } } },
        .cube => &.{ &.{ .{ 3, 7 }, .{ 12, 2 }, .{ 21, 7 }, .{ 21, 17 }, .{ 12, 22 }, .{ 3, 17 }, .{ 3, 7 }, .{ 12, 12 }, .{ 21, 7 } }, &.{ .{ 12, 12 }, .{ 12, 22 } } },
        .split => &.{ frame, v },
        .close => &.{ &.{ .{ 5, 5 }, .{ 19, 19 } }, &.{ .{ 19, 5 }, .{ 5, 19 } } },
        .grid => &.{ frame, h, v },
        .home => &.{ &paths.roof, &.{ .{ 5, 9 }, .{ 5, 21 }, .{ 10, 21 }, .{ 10, 14 }, .{ 14, 14 }, .{ 14, 21 }, .{ 19, 21 }, .{ 19, 9 } } },
        .folder => &.{ &.{ .{ 3, 19 }, .{ 3, 5 }, .{ 10, 5 }, .{ 12, 8 }, .{ 20, 8 }, .{ 20, 11 } }, &.{ .{ 3, 19 }, .{ 6, 11 }, .{ 22, 11 }, .{ 19, 19 }, .{ 3, 19 } } },
        .typography => &.{ &.{ .{ 2, 19 }, .{ 8, 4 }, .{ 14, 19 } }, &.{ .{ 5, 14 }, .{ 11, 14 } }, &.{ .{ 15, 11 }, .{ 17, 10 }, .{ 20, 10 }, .{ 21, 12 }, .{ 21, 19 } }, &.{ .{ 21, 14 }, .{ 17, 14 }, .{ 15.5, 16 }, .{ 16.5, 19 }, .{ 19, 19 }, .{ 21, 17 } } },
        .settings => &.{ &.{ .{ 3, 7 }, .{ 21, 7 } }, &.{ .{ 3, 17 }, .{ 21, 17 } }, &.{ .{ 8, 4 }, .{ 8, 10 } }, &.{ .{ 16, 14 }, .{ 16, 20 } } },
        .menu => &.{ h, &.{ .{ 4, 5 }, .{ 20, 5 } }, &.{ .{ 4, 19 }, .{ 20, 19 } } },
        .edit => &.{ &.{ .{ 3, 21 }, .{ 4, 16 }, .{ 17, 3 }, .{ 21, 7 }, .{ 8, 20 }, .{ 3, 21 } }, &.{ .{ 14, 6 }, .{ 18, 10 } } },
    };
}

pub fn pixels(size: f32) u32 {
    return @intFromFloat(std.math.clamp(@round(size), 1, 256));
}

pub fn draw(a: std.mem.Allocator, icon: Icon, side: u32) ![]u8 {
    const bytes = try a.alloc(u8, @as(usize, side) * side);
    @memset(bytes, 0);
    const k = @as(f32, @floatFromInt(side)) / 24;
    const radius = k * @as(f32, if (icon == .check) 1.65 else 1.1);
    for (strokes(icon)) |path| {
        for (path[0 .. path.len - 1], path[1..]) |p, q| {
            const dx = (q[0] - p[0]) * k;
            const dy = (q[1] - p[1]) * k;
            const len2 = dx * dx + dy * dy;
            for (0..side) |row| {
                const y = @as(f32, @floatFromInt(row)) + 0.5 - p[1] * k;
                for (bytes[row * side ..][0..side], 0..) |*pixel, col| {
                    const x = @as(f32, @floatFromInt(col)) + 0.5 - p[0] * k;
                    const t = std.math.clamp((x * dx + y * dy) / len2, 0, 1);
                    const u = x - dx * t;
                    const w = y - dy * t;
                    const coverage = std.math.clamp(radius + 0.5 - @sqrt(u * u + w * w), 0, 1);
                    pixel.* = @max(pixel.*, @as(u8, @intFromFloat(@round(coverage * 255))));
                }
            }
        }
    }
    return bytes;
}

test "each icon has ink at control size and double density" {
    for (std.enums.values(Icon)) |icon| {
        for ([_]u32{ 16, 32 }) |size| {
            const bitmap = try draw(std.testing.allocator, icon, size);
            defer std.testing.allocator.free(bitmap);
            try std.testing.expect(std.mem.max(u8, bitmap) > 150);
        }
    }
}
