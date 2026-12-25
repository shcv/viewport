//! Pictures that the app supplied, by the number of their slot. The graphics
//! layer copies each to a texture once, and again when `revision` changes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const UvRect = @import("gpu/atlas.zig").UvRect;

/// Instances carry the number as a float, which holds up to this exactly.
pub const MAX_ID = (1 << 24) - 1;
const MAX_SIDE = 16384;

/// Matches Picture in gfx/src/scene.rs.
pub const Picture = extern struct {
    /// Red, green, blue and opacity, a byte each. The colors are not
    /// multiplied by the opacity.
    pixels: [*]const u8,
    id: u32,
    width: u32,
    height: u32,
    revision: u32,
};

pub const Pictures = struct {
    allocator: Allocator,
    map: std.AutoArrayHashMapUnmanaged(u32, Picture) = .empty,
    revision: u32 = 0,

    pub fn deinit(self: *Pictures) void {
        for (self.map.values()) |p| self.allocator.free(bytes(p));
        self.map.deinit(self.allocator);
    }

    fn bytes(p: Picture) []const u8 {
        return p.pixels[0 .. @as(usize, p.width) * p.height * 4];
    }

    /// Copies the pixels. Setting a number again replaces its picture.
    pub fn set(self: *Pictures, id: u32, width: u32, height: u32, pixels: []const u8) !void {
        if (id == 0 or id > MAX_ID) return error.InvalidId;
        if (width == 0 or height == 0 or width > MAX_SIDE or height > MAX_SIDE) return error.InvalidSize;
        if (pixels.len != @as(usize, width) * height * 4) return error.InvalidSize;
        try self.map.ensureUnusedCapacity(self.allocator, 1);
        const own = try self.allocator.dupe(u8, pixels);
        self.remove(id);
        self.revision +%= 1;
        self.map.putAssumeCapacity(id, .{ .pixels = own.ptr, .id = id, .width = width, .height = height, .revision = self.revision });
    }

    pub fn remove(self: *Pictures, id: u32) void {
        if (self.map.fetchSwapRemove(id)) |old| self.allocator.free(bytes(old.value));
    }

    pub fn find(self: *const Pictures, shown: ?types.Picture) ?Picture {
        const p = shown orelse return null;
        return if (p == .slot) self.map.get(p.slot) else null;
    }
};

/// Where a picture goes in a box, and which part of it shows.
pub fn placed(p: Picture, fit: types.Fit, box: types.ComputedLayout) struct { box: types.ComputedLayout, uv: UvRect } {
    const all: UvRect = .{ .u0 = 0, .v0 = 0, .u1 = 1, .v1 = 1 };
    const w: f32 = @floatFromInt(p.width);
    const h: f32 = @floatFromInt(p.height);
    const kx = box.width / w;
    const ky = box.height / h;
    if (fit == .fill or kx <= 0 or ky <= 0) return .{ .box = box, .uv = all };
    if (fit == .contain) {
        const k = @min(kx, ky);
        return .{ .uv = all, .box = .{ .x = box.x + (box.width - w * k) / 2, .y = box.y + (box.height - h * k) / 2, .width = w * k, .height = h * k } };
    }
    const k = @max(kx, ky);
    const du = kx / k / 2;
    const dv = ky / k / 2;
    return .{ .box = box, .uv = .{ .u0 = 0.5 - du, .v0 = 0.5 - dv, .u1 = 0.5 + du, .v1 = 0.5 + dv } };
}

test "pictures fit, cover and stretch, and are replaced" {
    const t = std.testing;
    var all: Pictures = .{ .allocator = t.allocator };
    defer all.deinit();
    try all.set(7, 2, 1, &@as([8]u8, @splat(9)));
    const first = all.find(.{ .slot = 7 }).?;
    const box: types.ComputedLayout = .{ .x = 10, .y = 0, .width = 40, .height = 40 };
    try t.expectEqual(types.ComputedLayout{ .x = 10, .y = 10, .width = 40, .height = 20 }, placed(first, .contain, box).box);
    try t.expectEqual(UvRect{ .u0 = 0.25, .v0 = 0, .u1 = 0.75, .v1 = 1 }, placed(first, .cover, box).uv);
    try t.expectEqual(box, placed(first, .fill, box).box);
    try all.set(7, 1, 1, &.{ 1, 2, 3, 4 });
    try t.expect(all.find(.{ .slot = 7 }).?.revision != first.revision);
    try t.expectError(error.InvalidSize, all.set(8, 2, 2, &.{ 1, 2, 3, 4 }));
    try t.expectError(error.InvalidId, all.set(0, 1, 1, &.{ 1, 2, 3, 4 }));
    all.remove(7);
    try t.expect(all.find(.{ .slot = 7 }) == null);
}
