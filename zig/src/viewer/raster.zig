// raster.zig — RGBA framebuffer with clip-rect stack, source-over alpha
// compositing, and bitmap text drawing.
//
// Mirrors ../../../src/viewer/native/raster.ts. Unlike the terminal
// viewers there is no alpha-flattening special case here: translucent
// slot values composite naturally, painter's-algorithm order. A clip-rect
// stack scopes drawing (scroll regions). All drawing is pure CPU pixel
// work — no canvas, no GPU, no terminal — so output is byte-deterministic
// across platforms.

const std = @import("std");
const Allocator = std.mem.Allocator;
const color_mod = @import("../core/color.zig");
const font = @import("font.zig");

pub const RGBA = struct {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    /// 0–1.
    a: f32 = 1,
};

fn to255(v: f64) u8 {
    const clamped = @max(0.0, @min(1.0, v));
    return @intFromFloat(@round(clamped * 255.0));
}

/// Parse any supported color string (hex, oklch, rgb, …) to RGBA.
pub fn toRGBA(str: []const u8) ?RGBA {
    const c = color_mod.parseColor(str) orelse return null;
    const srgb = color_mod.colorToSrgb(c);
    return .{
        .r = to255(srgb.r),
        .g = to255(srgb.g),
        .b = to255(srgb.b),
        .a = @floatCast(c.alpha),
    };
}

const Clip = struct { x0: i32, y0: i32, x1: i32, y1: i32 };

pub const TextOptions = struct {
    bold: bool = false,
    underline: bool = false,
    strikethrough: bool = false,
};

fn ifloor(v: f32) i32 {
    return @intFromFloat(@floor(v));
}
fn iceil(v: f32) i32 {
    return @intFromFloat(@ceil(v));
}

pub const Framebuffer = struct {
    width: u32,
    height: u32,
    /// RGBA8, row-major.
    data: []u8,
    clips: std.ArrayList(Clip),
    allocator: Allocator,
    /// The kinds of the corners that the next boxes have, as
    /// `types.Corners.bits`. Zero if all are round.
    corners: u8 = 0,

    pub fn init(allocator: Allocator, width: u32, height: u32) !Framebuffer {
        const w = @max(1, width);
        const h = @max(1, height);
        const data = try allocator.alloc(u8, @as(usize, w) * @as(usize, h) * 4);
        @memset(data, 0);
        return .{ .width = w, .height = h, .data = data, .clips = .empty, .allocator = allocator };
    }

    pub fn deinit(self: *Framebuffer) void {
        self.allocator.free(self.data);
        self.clips.deinit(self.allocator);
    }

    pub fn clear(self: *Framebuffer, color: RGBA) void {
        var i: usize = 0;
        while (i < self.data.len) : (i += 4) {
            self.data[i] = color.r;
            self.data[i + 1] = color.g;
            self.data[i + 2] = color.b;
            self.data[i + 3] = 255;
        }
    }

    pub fn pushClip(self: *Framebuffer, x: f32, y: f32, w: f32, h: f32) void {
        const prev = self.clip();
        self.clips.append(self.allocator, .{
            .x0 = @max(prev.x0, ifloor(x)),
            .y0 = @max(prev.y0, ifloor(y)),
            .x1 = @min(prev.x1, iceil(x + w)),
            .y1 = @min(prev.y1, iceil(y + h)),
        }) catch {};
    }

    pub fn popClip(self: *Framebuffer) void {
        _ = self.clips.pop();
    }

    fn clip(self: *const Framebuffer) Clip {
        if (self.clips.items.len == 0) {
            return .{ .x0 = 0, .y0 = 0, .x1 = @intCast(self.width), .y1 = @intCast(self.height) };
        }
        return self.clips.items[self.clips.items.len - 1];
    }

    /// Composite a single pixel (source-over).
    pub fn blend(self: *Framebuffer, x: i32, y: i32, color: RGBA) void {
        const c = self.clip();
        if (x < c.x0 or x >= c.x1 or y < c.y0 or y >= c.y1) return;
        const i = (@as(usize, @intCast(y)) * self.width + @as(usize, @intCast(x))) * 4;
        const a = color.a;
        if (a <= 0) return;
        if (a >= 1) {
            self.data[i] = color.r;
            self.data[i + 1] = color.g;
            self.data[i + 2] = color.b;
            self.data[i + 3] = 255;
            return;
        }
        self.data[i] = blend8(self.data[i], color.r, a);
        self.data[i + 1] = blend8(self.data[i + 1], color.g, a);
        self.data[i + 2] = blend8(self.data[i + 2], color.b, a);
        self.data[i + 3] = 255;
    }

    fn blend8(dst: u8, src: u8, a: f32) u8 {
        const v = @as(f32, @floatFromInt(src)) * a + @as(f32, @floatFromInt(dst)) * (1 - a);
        // Halves go to the even number, as in TypeScript's Uint8ClampedArray.
        const down = @floor(v);
        const up = v - down > 0.5 or (v - down == 0.5 and @mod(down, 2) == 1);
        return @intFromFloat(@max(0.0, @min(255.0, if (up) down + 1 else down)));
    }

    /// Capsule centered in an unrotated w by h box, then rotated about
    /// its center. Match the surface shader's distance and coverage.
    pub fn strokeSegment(self: *Framebuffer, x: f32, y: f32, w: f32, h: f32, axis: [2]f32, color: RGBA) void {
        const cx = x + w / 2;
        const cy = y + h / 2;
        const half = @max(0, (w - h) / 2);
        const radius = h / 2;
        const dx = @abs(axis[0]) * half + radius + 1;
        const dy = @abs(axis[1]) * half + radius + 1;
        const bounds = self.clip();
        var j = @max(bounds.y0, ifloor(cy - dy));
        while (j < @min(bounds.y1, iceil(cy + dy))) : (j += 1) {
            var i = @max(bounds.x0, ifloor(cx - dx));
            while (i < @min(bounds.x1, iceil(cx + dx))) : (i += 1) {
                const px = @as(f32, @floatFromInt(i)) + 0.5 - cx;
                const py = @as(f32, @floatFromInt(j)) + 0.5 - cy;
                const t = std.math.clamp(px * axis[0] + py * axis[1], -half, half);
                const u = px - t * axis[0];
                const v = py - t * axis[1];
                var tint = color;
                tint.a *= std.math.clamp(0.5 + radius - @sqrt(u * u + v * v), 0, 1);
                self.blend(i, j, tint);
            }
        }
    }

    pub fn fillRect(self: *Framebuffer, x: f32, y: f32, w: f32, h: f32, color: RGBA) void {
        const c = self.clip();
        const x0 = @max(c.x0, ifloor(x));
        const y0 = @max(c.y0, ifloor(y));
        const x1 = @min(c.x1, iceil(x + w));
        const y1 = @min(c.y1, iceil(y + h));
        var py = y0;
        while (py < y1) : (py += 1) {
            var px = x0;
            while (px < x1) : (px += 1) {
                self.blend(px, py, color);
            }
        }
    }

    /// Stroke a rectangle border of the given width, inset into the rect.
    pub fn strokeRect(self: *Framebuffer, x: f32, y: f32, w: f32, h: f32, width: f32, color: RGBA) void {
        const bw = @max(1.0, @round(width));
        self.fillRect(x, y, w, bw, color); // top
        self.fillRect(x, y + h - bw, w, bw, color); // bottom
        self.fillRect(x, y + bw, bw, h - 2 * bw, color); // left
        self.fillRect(x + w - bw, y + bw, bw, h - 2 * bw, color); // right
    }

    /// Fill a rounded rectangle using an antialiased signed-distance-field
    /// coverage mask (the Inigo Quilez rounded-box SDF). Must match
    /// ../../../src/viewer/native/raster.ts's `fillRoundedRect`
    /// operation-for-operation — same formula, same order, both in f64 —
    /// this is the cross-implementation pixel-parity contract (see
    /// zig/CLAUDE.md's GPU section). `radius` is clamped to `min(w, h) / 2`;
    /// `radius <= 0` falls back to plain `fillRect`, so every pre-existing
    /// non-rounded golden scene is untouched byte-for-byte.
    pub fn fillRoundedRect(self: *Framebuffer, x: f32, y: f32, w: f32, h: f32, radius: f32, color: RGBA) void {
        if (radius <= 0) {
            self.fillRect(x, y, w, h, color);
            return;
        }
        if (self.corners != 0) return self.cornered(x, y, w, h, radius, .fill, color);
        const c = self.clip();
        const x0 = @max(c.x0, ifloor(x));
        const x1 = @min(c.x1, iceil(x + w));
        const y0 = @max(c.y0, ifloor(y));
        const y1 = @min(c.y1, iceil(y + h));

        const xf: f64 = x;
        const yf: f64 = y;
        const wf: f64 = w;
        const hf: f64 = h;
        const hw: f64 = wf / 2.0;
        const hh: f64 = hf / 2.0;
        const r: f64 = @min(@as(f64, radius), @min(hw, hh));
        const cx: f64 = xf + hw;
        const cy: f64 = yf + hh;
        const base_alpha: f64 = color.a;

        var py = y0;
        while (py < y1) : (py += 1) {
            const py5: f64 = @as(f64, @floatFromInt(py)) + 0.5;
            const dy = @abs(py5 - cy) - (hh - r);
            var px = x0;
            while (px < x1) : (px += 1) {
                const px5: f64 = @as(f64, @floatFromInt(px)) + 0.5;
                const dx = @abs(px5 - cx) - (hw - r);
                const qx_pos = @max(dx, 0.0);
                const qy_pos = @max(dy, 0.0);
                const d = @sqrt(qx_pos * qx_pos + qy_pos * qy_pos) + @min(@max(dx, dy), 0.0) - r;
                const coverage = @min(1.0, @max(0.0, 0.5 - d));
                if (coverage <= 0.0) continue;
                self.blend(px, py, .{ .r = color.r, .g = color.g, .b = color.b, .a = @floatCast(base_alpha * coverage) });
            }
        }
    }

    /// The filling of a box with a solid border, up to the border's inner edge.
    /// `strokeRoundedRect` smooths that edge and the outer one. Were the filling
    /// smoothed as well, pixels on the corner would be covered twice.
    pub fn fillInsideBorder(self: *Framebuffer, x: f32, y: f32, w: f32, h: f32, radius: f32, width: f32, color: RGBA) void {
        if (self.corners != 0) return self.cornered(x, y, w, h, radius, .{ .under = width }, color);
        const c = self.clip();
        const bw: f64 = @max(1.0, @round(width));
        const hw: f64 = @as(f64, w) / 2.0;
        const hh: f64 = @as(f64, h) / 2.0;
        const r: f64 = @max(0.0, @min(@as(f64, radius), @min(hw, hh)) - bw);
        const inner_hw: f64 = @max(0.0, hw - bw);
        const inner_hh: f64 = @max(0.0, hh - bw);
        const cx: f64 = @as(f64, x) + hw;
        const cy: f64 = @as(f64, y) + hh;
        var py = @max(c.y0, ifloor(y));
        while (py < @min(c.y1, iceil(y + h))) : (py += 1) {
            const dy = @abs(@as(f64, @floatFromInt(py)) + 0.5 - cy) - (inner_hh - r);
            var px = @max(c.x0, ifloor(x));
            while (px < @min(c.x1, iceil(x + w))) : (px += 1) {
                const dx = @abs(@as(f64, @floatFromInt(px)) + 0.5 - cx) - (inner_hw - r);
                const qx = @max(dx, 0.0);
                const qy = @max(dy, 0.0);
                if (@sqrt(qx * qx + qy * qy) + @min(@max(dx, dy), 0.0) - r < 0.5) self.blend(px, py, color);
            }
        }
    }

    /// A box whose corners are not all round. Must match
    /// ../../../src/viewer/native/raster.ts and gpu/rect.wgsl. Lines and what is
    /// under them follow from the distance to the outer edge.
    fn cornered(self: *Framebuffer, x: f32, y: f32, w: f32, h: f32, radius: f32, what: union(enum) { fill, under: f64, line: f64, shadow: f64 }, color: RGBA) void {
        const c = self.clip();
        const hw = @as(f64, w) / 2;
        const hh = @as(f64, h) / 2;
        const r = @min(@as(f64, radius), hw, hh);
        const more: f32 = if (what == .shadow) @floatCast(what.shadow) else 0;
        var py = @max(c.y0, ifloor(y - more));
        while (py < @min(c.y1, iceil(y + h + more))) : (py += 1) {
            const dy = @as(f64, @floatFromInt(py)) + 0.5 - (@as(f64, y) + hh);
            var px = @max(c.x0, ifloor(x - more));
            while (px < @min(c.x1, iceil(x + w + more))) : (px += 1) {
                const dx = @as(f64, @floatFromInt(px)) + 0.5 - (@as(f64, x) + hw);
                const at: u3 = if (dy < 0) (if (dx < 0) 0 else 2) else (if (dx < 0) 6 else 4);
                const qx = @abs(dx) - hw;
                const qy = @abs(dy) - hh;
                const d = switch (@as(u2, @truncate(self.corners >> at))) {
                    1 => @max(qx, qy, (qx + qy + r) * std.math.sqrt1_2),
                    2 => box(qx, qy, 0),
                    else => box(qx + r, qy + r, r),
                };
                const covered = switch (what) {
                    .fill => std.math.clamp(0.5 - d, 0, 1),
                    .under => |line| if (d + @max(1, @round(line)) < 0.5) @as(f64, 1) else 0,
                    .line => |line| std.math.clamp(0.5 - d, 0, 1) * std.math.clamp(0.5 + d + @max(1, @round(line)), 0, 1),
                    .shadow => |blur| soft: {
                        const t = std.math.clamp((blur - d) / (2 * blur), 0, 1);
                        break :soft t * t * (3 - 2 * t);
                    },
                };
                if (covered > 0) self.blend(px, py, .{ .r = color.r, .g = color.g, .b = color.b, .a = @floatCast(color.a * covered) });
            }
        }
    }

    fn box(qx: f64, qy: f64, r: f64) f64 {
        const ox = @max(qx, 0);
        const oy = @max(qy, 0);
        return @sqrt(ox * ox + oy * oy) + @min(@max(qx, qy), 0) - r;
    }

    /// A box with soft edges: full inside, gone `blur` outside.
    pub fn fillShadow(self: *Framebuffer, x: f32, y: f32, w: f32, h: f32, radius: f32, blur: f32, color: RGBA) void {
        if (blur <= 0) return self.fillRoundedRect(x, y, w, h, radius, color);
        const c = self.clip();
        const half = [2]f32{ w / 2, h / 2 };
        const corner = @min(@max(radius, blur / 2), half[0], half[1]);
        if (self.corners != 0) return self.cornered(x, y, w, h, corner, .{ .shadow = blur }, color);
        var py = @max(c.y0, ifloor(y - blur));
        while (py < @min(c.y1, iceil(y + h + blur))) : (py += 1) {
            const dy = @abs(@as(f32, @floatFromInt(py)) + 0.5 - y - half[1]) - (half[1] - corner);
            var px = @max(c.x0, ifloor(x - blur));
            while (px < @min(c.x1, iceil(x + w + blur))) : (px += 1) {
                const dx = @abs(@as(f32, @floatFromInt(px)) + 0.5 - x - half[0]) - (half[0] - corner);
                const d = @sqrt(@max(dx, 0) * @max(dx, 0) + @max(dy, 0) * @max(dy, 0)) + @min(@max(dx, dy), 0) - corner;
                const t = std.math.clamp((blur - d) / (2 * blur), 0, 1);
                var soft = color;
                soft.a *= t * t * (3 - 2 * t);
                if (soft.a > 0) self.blend(px, py, soft);
            }
        }
    }

    /// Stroke a rounded-rect border ring via two SDF evaluations (outer
    /// minus inner), inset into the rect by `width`. Mirrors
    /// `fillRoundedRect`'s formula/rounding exactly (and
    /// ../../../src/viewer/native/raster.ts's `strokeRoundedRect`) — see
    /// that method's doc comment for the shared contract.
    pub fn strokeRoundedRect(self: *Framebuffer, x: f32, y: f32, w: f32, h: f32, radius: f32, width: f32, color: RGBA) void {
        if (radius <= 0) {
            self.strokeRect(x, y, w, h, width, color);
            return;
        }
        if (self.corners != 0) return self.cornered(x, y, w, h, radius, .{ .line = width }, color);
        const c = self.clip();
        const x0 = @max(c.x0, ifloor(x));
        const x1 = @min(c.x1, iceil(x + w));
        const y0 = @max(c.y0, ifloor(y));
        const y1 = @min(c.y1, iceil(y + h));
        const bw_i32 = @max(1, @as(i32, @intFromFloat(@round(width))));
        const bw: f64 = @floatFromInt(bw_i32);

        const xf: f64 = x;
        const yf: f64 = y;
        const wf: f64 = w;
        const hf: f64 = h;
        const hw: f64 = wf / 2.0;
        const hh: f64 = hf / 2.0;
        const r_outer: f64 = @min(@as(f64, radius), @min(hw, hh));
        const r_inner: f64 = @max(0.0, r_outer - bw);
        const inner_hw: f64 = @max(0.0, hw - bw);
        const inner_hh: f64 = @max(0.0, hh - bw);
        const cx: f64 = xf + hw;
        const cy: f64 = yf + hh;
        const base_alpha: f64 = color.a;

        var py = y0;
        while (py < y1) : (py += 1) {
            const py5: f64 = @as(f64, @floatFromInt(py)) + 0.5;
            const dy_outer = @abs(py5 - cy) - (hh - r_outer);
            const dy_inner = @abs(py5 - cy) - (inner_hh - r_inner);
            var px = x0;
            while (px < x1) : (px += 1) {
                const px5: f64 = @as(f64, @floatFromInt(px)) + 0.5;
                const dx_outer = @abs(px5 - cx) - (hw - r_outer);
                const qx_outer = @max(dx_outer, 0.0);
                const qy_outer = @max(dy_outer, 0.0);
                const d_outer = @sqrt(qx_outer * qx_outer + qy_outer * qy_outer) + @min(@max(dx_outer, dy_outer), 0.0) - r_outer;
                const outer_coverage = @min(1.0, @max(0.0, 0.5 - d_outer));
                if (outer_coverage <= 0.0) continue;

                const dx_inner = @abs(px5 - cx) - (inner_hw - r_inner);
                const qx_inner = @max(dx_inner, 0.0);
                const qy_inner = @max(dy_inner, 0.0);
                const d_inner = @sqrt(qx_inner * qx_inner + qy_inner * qy_inner) + @min(@max(dx_inner, dy_inner), 0.0) - r_inner;
                const inner_exclusion = @min(1.0, @max(0.0, 0.5 + d_inner));
                const coverage = outer_coverage * inner_exclusion;
                if (coverage <= 0.0) continue;
                self.blend(px, py, .{ .r = color.r, .g = color.g, .b = color.b, .a = @floatCast(base_alpha * coverage) });
            }
        }
    }

    /// Draw one line of text at (x, y) = top-left of the line box. `bold`
    /// renders a second pass offset 1px right (synthetic bold). Returns
    /// the advance width in px.
    pub fn drawText(self: *Framebuffer, x: f32, y: f32, text: []const u8, size: ?f32, color: RGBA, opts: TextOptions) f32 {
        const s = font.scaleFor(size);
        const cx0: f32 = @round(x);
        var cx = cx0;
        const top: f32 = @round(y) + font.ASCENT_PAD * s;

        var it = (std.unicode.Utf8View.init(text) catch return 0).iterator();
        while (it.nextCodepointSlice()) |ch| {
            const rows = font.glyph(ch);
            const drop: f32 = if (font.isDescender(ch)) 2 * s else 0;
            for (rows, 0..) |row, gy| {
                for (row, 0..) |ink, gx| {
                    if (ink != 'X') continue;
                    const gxf: f32 = @floatFromInt(gx);
                    const gyf: f32 = @floatFromInt(gy);
                    self.fillRect(cx + gxf * s, top + drop + gyf * s, s, s, color);
                    if (opts.bold) self.fillRect(cx + gxf * s + 1, top + drop + gyf * s, s, s, color);
                }
            }
            cx += font.ADVANCE * s;
        }
        const advance = cx - cx0;
        if (opts.underline) {
            self.fillRect(x, y + (font.ASCENT_PAD + @as(f32, @floatFromInt(font.GLYPH_H))) * s + 1, advance, s, color);
        }
        if (opts.strikethrough) {
            self.fillRect(x, y + (font.ASCENT_PAD + @floor(@as(f32, @floatFromInt(font.GLYPH_H)) / 2)) * s, advance, s, color);
        }
        return advance;
    }

    pub fn lineHeight(self: *const Framebuffer, size: ?f32) f32 {
        _ = self;
        return font.LINE_HEIGHT * font.scaleFor(size);
    }

    /// Blit an alpha-only (one coverage byte per pixel) glyph bitmap at
    /// (x, y) = top-left, tinting by `color` (its own alpha further scales
    /// the per-pixel coverage). This is the platform-shaping counterpart to
    /// `drawText`'s per-glyph inline blit: `drawText` draws the embedded
    /// bitmap font's fixed 'X'-or-not ink directly; this instead composites
    /// an externally-rasterized coverage bitmap (FreeType's antialiased
    /// glyph bitmap via `text_stack.PlatformStack.rasterizeGlyph`), so a
    /// platform-mode paint pass can reuse the same `Framebuffer` clip stack
    /// and blending — see `paint.zig`'s stack-aware text path. `ink` is text
    /// and icons, whose edges get `contrast`.
    pub fn drawGlyphBitmap(self: *Framebuffer, x: f32, y: f32, width: u32, height: u32, bitmap: []const u8, color: RGBA, kind: enum { ink, shape }) void {
        if (width == 0 or height == 0) return;
        const x0f = @round(x);
        const y0f = @round(y);
        var row: u32 = 0;
        while (row < height) : (row += 1) {
            var col: u32 = 0;
            while (col < width) : (col += 1) {
                const coverage = bitmap[row * width + col];
                if (coverage == 0) continue;
                const covered = @as(f32, @floatFromInt(coverage)) / 255.0;
                const a = color.a * if (kind == .ink) contrast(covered, color) else covered;
                self.blend(
                    @intFromFloat(x0f + @as(f32, @floatFromInt(col))),
                    @intFromFloat(y0f + @as(f32, @floatFromInt(row))),
                    .{ .r = color.r, .g = color.g, .b = color.b, .a = a },
                );
            }
        }
    }
};

/// Light text looks thinner than dark text with the same coverage, so its edges
/// are made stronger. Fitted to what Chromium draws. Same as glyph.wgsl.
fn contrast(covered: f32, color: RGBA) f32 {
    const light = (0.3 * @as(f32, @floatFromInt(color.r)) + 0.59 * @as(f32, @floatFromInt(color.g)) + 0.11 * @as(f32, @floatFromInt(color.b))) / 255;
    const k = 0.08 + 0.3 * light;
    return covered * (1 + k) / (1 + covered * k);
}

// ── Tests ──────────────────────────────────────────────────────────

const testing = std.testing;

fn pixelAt(fb: *const Framebuffer, x: u32, y: u32) [4]u8 {
    const i = (y * fb.width + x) * 4;
    return .{ fb.data[i], fb.data[i + 1], fb.data[i + 2], fb.data[i + 3] };
}

test "toRGBA parses hex colors" {
    const c = toRGBA("#ff0000").?;
    try testing.expectEqual(@as(u8, 255), c.r);
    try testing.expectEqual(@as(u8, 0), c.g);
    try testing.expectEqual(@as(u8, 0), c.b);
}

test "clear fills every pixel opaque" {
    var fb = try Framebuffer.init(testing.allocator, 4, 4);
    defer fb.deinit();
    fb.clear(.{ .r = 10, .g = 20, .b = 30, .a = 1 });
    try testing.expectEqual([4]u8{ 10, 20, 30, 255 }, pixelAt(&fb, 2, 2));
}

test "fillRect respects the active clip" {
    var fb = try Framebuffer.init(testing.allocator, 10, 10);
    defer fb.deinit();
    fb.clear(.{ .r = 0, .g = 0, .b = 0, .a = 1 });
    fb.pushClip(0, 0, 5, 5);
    fb.fillRect(0, 0, 10, 10, .{ .r = 255, .g = 255, .b = 255, .a = 1 });
    fb.popClip();

    try testing.expectEqual([4]u8{ 255, 255, 255, 255 }, pixelAt(&fb, 2, 2));
    try testing.expectEqual([4]u8{ 0, 0, 0, 255 }, pixelAt(&fb, 7, 7));
}

test "blend composites translucent colors over the backdrop" {
    var fb = try Framebuffer.init(testing.allocator, 2, 2);
    defer fb.deinit();
    fb.clear(.{ .r = 0, .g = 0, .b = 0, .a = 1 });
    fb.blend(0, 0, .{ .r = 255, .g = 255, .b = 255, .a = 0.5 });
    const p = pixelAt(&fb, 0, 0);
    try testing.expect(p[0] > 100 and p[0] < 155);
    try testing.expectEqual(@as(u8, 255), p[3]); // output is always opaque
}

test "drawText paints ink pixels for a known glyph" {
    var fb = try Framebuffer.init(testing.allocator, 20, 20);
    defer fb.deinit();
    fb.clear(.{ .r = 0, .g = 0, .b = 0, .a = 1 });
    const advance = fb.drawText(0, 0, "I", 12, .{ .r = 255, .g = 255, .b = 255, .a = 1 }, .{});
    try testing.expectEqual(@as(f32, font.ADVANCE), advance);
    // The 'I' glyph's top row is "..X..": column 2 should be lit near the top.
    const p = pixelAt(&fb, 2, @intFromFloat(font.ASCENT_PAD));
    try testing.expectEqual(@as(u8, 255), p[0]);
}

test "bold synthesizes a second offset pass" {
    var fb = try Framebuffer.init(testing.allocator, 20, 20);
    defer fb.deinit();
    fb.clear(.{ .r = 0, .g = 0, .b = 0, .a = 1 });
    const white: RGBA = .{ .r = 255, .g = 255, .b = 255, .a = 1 };
    _ = fb.drawText(0, 0, "I", 12, white, .{ .bold = true });
    const p = pixelAt(&fb, 3, @intFromFloat(font.ASCENT_PAD));
    try testing.expectEqual(@as(u8, 255), p[0]);
}

test "drawGlyphBitmap composites an alpha-only coverage bitmap, tinted by color" {
    var fb = try Framebuffer.init(testing.allocator, 10, 10);
    defer fb.deinit();
    fb.clear(.{ .r = 0, .g = 0, .b = 0, .a = 1 });

    // 2x2 bitmap: full coverage top-left, half coverage elsewhere, none bottom-right.
    const bitmap = [_]u8{ 255, 128, 64, 0 };
    fb.drawGlyphBitmap(0, 0, 2, 2, &bitmap, .{ .r = 255, .g = 255, .b = 255, .a = 1 }, .shape);

    try testing.expectEqual(@as(u8, 255), pixelAt(&fb, 0, 0)[0]); // full coverage -> full white
    try testing.expectEqual(@as(u8, 0), pixelAt(&fb, 1, 1)[0]); // zero coverage -> untouched
    // Partial coverage blends partway between black and white.
    const partial = pixelAt(&fb, 1, 0)[0];
    try testing.expect(partial > 0 and partial < 255);
}

test "drawGlyphBitmap respects the active clip" {
    var fb = try Framebuffer.init(testing.allocator, 10, 10);
    defer fb.deinit();
    fb.clear(.{ .r = 0, .g = 0, .b = 0, .a = 1 });
    fb.pushClip(0, 0, 1, 1);
    const bitmap = [_]u8{ 255, 255, 255, 255 };
    fb.drawGlyphBitmap(0, 0, 2, 2, &bitmap, .{ .r = 255, .g = 255, .b = 255, .a = 1 }, .shape);
    fb.popClip();

    try testing.expectEqual(@as(u8, 255), pixelAt(&fb, 0, 0)[0]); // inside clip
    try testing.expectEqual(@as(u8, 0), pixelAt(&fb, 1, 1)[0]); // outside clip, untouched
}

test "a filling under a solid border leaves the corner's edge to the border" {
    const a = testing.allocator;
    const ink: RGBA = .{ .r = 0, .g = 0, .b = 0, .a = 1 };
    const white: RGBA = .{ .r = 255, .g = 255, .b = 255, .a = 1 };
    var whole = try Framebuffer.init(a, 24, 24);
    defer whole.deinit();
    var parts = try Framebuffer.init(a, 24, 24);
    defer parts.deinit();
    whole.fillRect(0, 0, 24, 24, white);
    // The same color for both, so together they must look like one box.
    whole.fillRoundedRect(2, 2, 20, 20, 6, ink);
    for ([_]f32{ 1, 2, 3 }) |width| {
        parts.fillRect(0, 0, 24, 24, white);
        parts.fillInsideBorder(2, 2, 20, 20, 6, width, ink);
        parts.strokeRoundedRect(2, 2, 20, 20, 6, width, ink);
        for (whole.data, parts.data) |x, y| try testing.expect(@max(x, y) - @min(x, y) <= 1);
    }
}

test "light text gets stronger edges than dark text, and full coverage stays full" {
    const dark: RGBA = .{ .r = 0, .g = 0, .b = 0, .a = 1 };
    const light: RGBA = .{ .r = 255, .g = 255, .b = 255, .a = 1 };
    try testing.expect(contrast(0.5, light) > contrast(0.5, dark));
    for ([_]RGBA{ dark, light }) |c| {
        try testing.expectEqual(@as(f32, 0), contrast(0, c));
        try testing.expectApproxEqAbs(@as(f32, 1), contrast(1, c), 1e-6);
    }
}
