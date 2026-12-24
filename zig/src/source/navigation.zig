//! Pan and zoom for app-drawn surfaces. The app supplies an initial
//! projection into logical units. Apply this transform to that projection,
//! using the surface center as origin so resize preserves the focal point.
const std = @import("std");
const Rect = @import("../core/types.zig").ComputedLayout;
const Point = [2]f32;

pub const Navigation = struct {
    zoom: f32 = 1,
    offset: Point = .{ 0, 0 },
    min: f32 = 0.25,
    max: f32 = 12,

    pub fn reset(self: *Navigation) void {
        self.zoom = 1;
        self.offset = .{ 0, 0 };
    }

    pub fn project(self: Navigation, area: Rect, local: Point) Point {
        const c = center(area);
        return .{
            c[0] + self.offset[0] + (local[0] - c[0]) * self.zoom,
            c[1] + self.offset[1] + (local[1] - c[1]) * self.zoom,
        };
    }

    pub fn unproject(self: Navigation, area: Rect, local: Point) Point {
        const c = center(area);
        return .{
            c[0] + (local[0] - c[0] - self.offset[0]) / self.zoom,
            c[1] + (local[1] - c[1] - self.offset[1]) / self.zoom,
        };
    }

    pub fn center(area: Rect) Point {
        return .{ area.width / 2, area.height / 2 };
    }

    /// The new center and delta of the contacts, in surface-local logical
    /// coordinates. A wheel uses delta zero, a pan uses ratio one.
    pub fn change(self: *Navigation, area: Rect, point: Point, delta: Point, ratio: f32) void {
        if (!(ratio > 0 and self.min > 0 and self.min <= 1 and self.max >= 1 and self.zoom > 0)) return;
        for ([_]f32{ area.width, area.height, point[0], point[1], delta[0], delta[1], ratio, self.max }) |n| {
            if (!std.math.isFinite(n) or @abs(n) > 1e7) return;
        }
        const c = center(area);
        const next = std.math.clamp(self.zoom * ratio, self.min, self.max);
        const applied = next / self.zoom;
        for (0..2) |axis| {
            const p = point[axis] - c[axis];
            const value = p + (self.offset[axis] + delta[axis] - p) * applied;
            const limit = @max(0, c[axis]) * @max(1, next);
            self.offset[axis] = std.math.clamp(value, -limit, limit);
        }
        self.zoom = next;
    }
};

test "pinch follows a translated centroid even at zoom limits" {
    const t = std.testing;
    const area = Rect{ .width = 640, .height = 360 };
    var camera = Navigation{ .max = 2 };
    const p = Point{ 120, 108 };
    camera.change(area, .{ 132, 104 }, .{ 12, -4 }, 3);
    try t.expectEqual(2, camera.zoom);
    try t.expectEqual(Point{ 132, 104 }, camera.project(area, p));
    try t.expectEqual(p, camera.unproject(area, .{ 132, 104 }));
    camera.change(area, p, .{ -12, 4 }, 0.5);
    try t.expectEqual(p, camera.project(area, p));
    camera.change(area, p, .{ 0, 0 }, std.math.inf(f32));
    try t.expectEqual(1, camera.zoom);
}
