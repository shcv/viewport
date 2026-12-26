//! Shared C layout for the Rust and native wgpu renderers.
const std = @import("std");
const scene_mod = @import("scene.zig");

pub const RectInstance = extern struct {
    rect: [4]f32, // x, y, w, h
    // r, g, b, a (0..1). Negative alpha: part of a shape, whose `style` is
    // where its coverage is in the atlas (u0, v0, u1, v1). A negative u0 means
    // that all of it is covered.
    // -2 or less: a picture. Red has its number, green the corner radius, blue their kinds, and
    // `style` the part that shows. Alpha is minus two minus its opacity.
    color: [4]f32,
    clip: [4]f32, // x0, y0, x1, y1
    // corner radius (negative: filled up to the inner edge of a border as wide
    // as the next number), border width (negative: a shadow's blur), optional stroke axis (x, y) or, if y is two, the kinds of the corners in x — packed into one
    // vec4f slot rather than two separate f32 attributes, since WGSL
    // vertex attributes are most naturally declared in vec4 chunks and
    // this avoids a 5th/6th attribute slot for two scalars.
    style: [4]f32,
};

pub const GlyphInstance = extern struct {
    rect: [4]f32,
    uv: [4]f32, // u0, v0, u1, v1
    color: [4]f32,
    clip: [4]f32,
};

fn colorToArray(c4: scene_mod.Color) [4]f32 {
    return .{
        @as(f32, @floatFromInt(c4.r)) / 255.0,
        @as(f32, @floatFromInt(c4.g)) / 255.0,
        @as(f32, @floatFromInt(c4.b)) / 255.0,
        c4.a,
    };
}

fn clipToArray(clip: scene_mod.ClipRect) [4]f32 {
    return .{ clip.x0, clip.y0, clip.x1, clip.y1 };
}

/// `scale` is target pixels per layout unit. At any scale but 1, edges snap to
/// whole pixels so thin lines stay sharp.
pub fn rectInstance(r: scene_mod.RectPrimitive, scale: f32) RectInstance {
    if (r.mask) |mask| {
        var color = colorToArray(r.color);
        color[3] = -color[3];
        // Already on whole pixels, or being scaled, when the parts must meet.
        return .{
            .rect = .{ r.x * scale, r.y * scale, r.w * scale, r.h * scale },
            .color = color,
            .clip = scaleClip(r.clip, scale),
            .style = if (mask.uv) |uv| .{ uv.u0, uv.v0, uv.u1, uv.v1 } else .{ -1, 0, 0, 0 },
        };
    }
    if (r.picture) |p| return .{
        .rect = if (p.scaled) .{ r.x * scale, r.y * scale, r.w * scale, r.h * scale } else scaleBox(r.x, r.y, r.w, r.h, scale),
        .color = .{ @floatFromInt(p.id), r.corner_radius * scale, @floatFromInt(r.corners), -2 - r.color.a },
        .clip = scaleClip(r.clip, scale),
        .style = .{ p.uv.u0, p.uv.v0, p.uv.u1, p.uv.v1 },
    };
    if (r.stroke_axis) |axis| return .{
        // Keep the fractional endpoints of adjacent strokes together.
        .rect = .{ r.x * scale, r.y * scale, r.w * scale, r.h * scale },
        .color = colorToArray(r.color),
        .clip = scaleClip(r.clip, scale),
        .style = .{ r.corner_radius * scale, 0, axis[0], axis[1] },
    };
    // Two is no direction of a line.
    const kinds: f32 = @floatFromInt(r.corners);
    const mark: f32 = if (r.corners == 0) 0 else 2;
    if (r.under > 0 and r.corner_radius > 0) return .{
        .rect = scaleBox(r.x, r.y, r.w, r.h, scale),
        .color = colorToArray(r.color),
        .clip = scaleClip(r.clip, scale),
        .style = .{ -r.corner_radius * scale, scaleBorder(r.under, scale), kinds, mark },
    };
    return .{
        .rect = scaleBox(r.x, r.y, r.w, r.h, scale),
        .color = colorToArray(r.color),
        .clip = scaleClip(r.clip, scale),
        .style = .{ r.corner_radius * scale, if (r.blur > 0) -r.blur * scale else scaleBorder(r.border_width, scale), kinds, mark },
    };
}

pub fn glyphInstance(g: scene_mod.GlyphPrimitive, scale: f32) GlyphInstance {
    return .{
        .rect = if (g.scaled) .{ g.x * scale, g.y * scale, g.w * scale, g.h * scale } else scaleBox(g.x, g.y, g.w, g.h, scale),
        .uv = .{ g.uv.u0, g.uv.v0, g.uv.u1, g.uv.v1 },
        .color = colorToArray(g.color),
        .clip = scaleClip(g.clip, scale),
    };
}

pub fn scaleBox(x: f32, y: f32, w: f32, h: f32, scale: f32) [4]f32 {
    if (scale == 1) return .{ x, y, w, h };
    const x0 = @round(x * scale);
    const y0 = @round(y * scale);
    // Anything visible keeps at least one pixel.
    const least_w: f32 = if (w > 0) 1 else 0;
    const least_h: f32 = if (h > 0) 1 else 0;
    return .{ x0, y0, @max(least_w, @round((x + w) * scale) - x0), @max(least_h, @round((y + h) * scale) - y0) };
}

fn scaleClip(clip: scene_mod.ClipRect, scale: f32) [4]f32 {
    const c4 = clipToArray(clip);
    if (scale == 1) return c4;
    return .{ @round(c4[0] * scale), @round(c4[1] * scale), @round(c4[2] * scale), @round(c4[3] * scale) };
}

fn scaleBorder(width: f32, scale: f32) f32 {
    if (scale == 1 or width <= 0) return width;
    return @max(1, @round(width * scale));
}

test "display scale: unchanged at 1, whole pixels otherwise, thin lines survive" {
    const r: scene_mod.RectPrimitive = .{ .x = 1.3, .y = 2, .w = 10, .h = 1, .color = .{}, .corner_radius = 4, .border_width = 1, .clip = .FULL };
    try std.testing.expectEqual([4]f32{ 1.3, 2, 10, 1 }, rectInstance(r, 1).rect);
    try std.testing.expectEqual([4]f32{ 3, 4, 20, 2 }, rectInstance(r, 2).rect);
    try std.testing.expectEqual([4]f32{ 8, 2, 0, 0 }, rectInstance(r, 2).style);
    const small = rectInstance(r, 0.25);
    try std.testing.expectEqual(@as(f32, 1), small.rect[3]);
    try std.testing.expectEqual(@as(f32, 1), small.style[1]);
}
