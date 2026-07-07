// atlas.zig — alpha-only (R8) glyph texture atlas built from the embedded
// bitmap font (../font.zig), shelf/row bin-packed. GPU analogue of what
// ../raster.zig's `drawText` does per-call on the CPU: instead of blitting
// ink pixels straight into a framebuffer, each glyph shape is rasterized
// once into a shared texture, and the GPU renderer (../gpu/wgpu_renderer.zig)
// samples it per glyph-quad instance, multiplying by the instance's color
// (see specs/research/text-rendering-zed.org, "alpha-only glyph atlas ...
// color is applied by multiplication in the shader").
//
// Because the bitmap font has exactly one rasterized form per character
// (no hinting/antialiasing variation, no subpixel positioning), the atlas
// holds exactly one region per covered character today. The lookup `Key`
// carries a `variant` byte anyway — reserved for the platform-shaping
// follow-up's subpixel-offset variants (up to 16 per glyph, per the Zed
// research notes) — so adding those later is a key-space change, not an
// atlas-format change.

const std = @import("std");
const Allocator = std.mem.Allocator;
const font = @import("../font.zig");

/// A packed region in atlas pixel space.
pub const PixelRect = struct { x: u32, y: u32, w: u32, h: u32 };

/// Normalized ([0,1]) UV rect, ready for a vertex/instance buffer.
pub const UvRect = struct { u0: f32, v0: f32, u1: f32, v1: f32 };

pub const Key = struct {
    bytes: [4]u8 = .{ 0, 0, 0, 0 },
    len: u8 = 0,
    /// Subpixel-offset rasterization variant (`text_stack.SubpixelVariant`,
    /// stored as its raw `u8`): always 0 ("no variation") for `Key.make`'s
    /// codepoint entries, since the canonical bitmap font has no
    /// antialiasing to vary by fractional pen position (see
    /// `text_stack.SubpixelVariant`'s doc comment) — meaningful only for
    /// `Key.forGlyphId`'s platform-shaping entries.
    variant: u8 = 0,

    fn make(ch: []const u8, variant: u8) Key {
        std.debug.assert(ch.len <= 4);
        var k: Key = .{ .len = @intCast(ch.len), .variant = variant };
        @memcpy(k.bytes[0..ch.len], ch);
        return k;
    }

    /// Key for a platform-shaping glyph: `glyph_id` is an opaque FreeType/
    /// HarfBuzz glyph index (see `text_stack.ShapedGlyph.glyph_id`), not a
    /// codepoint — distinguished from `Key.make`'s codepoint keys by
    /// `len = 5` (one byte more than any single UTF-8 codepoint can
    /// produce, so the two key spaces can never collide) even though both
    /// happen to share the same 4-byte `bytes` storage width; the glyph id
    /// itself needs the full 4 bytes, so this stores it in `bytes` and
    /// marks `len` as a sentinel rather than trying to also fit it in
    /// `bytes[0..len]`.
    pub fn forGlyphId(glyph_id: u32, variant: u8) Key {
        var k: Key = .{ .len = 5, .variant = variant };
        std.mem.writeInt(u32, &k.bytes, glyph_id, .little);
        return k;
    }

    fn slice(self: *const Key) []const u8 {
        return self.bytes[0..@min(self.len, self.bytes.len)];
    }
};

const KeyContext = struct {
    pub fn hash(_: KeyContext, k: Key) u64 {
        // `len` is mixed in explicitly (not just used to bound `slice()`)
        // so a 4-byte codepoint key and a `forGlyphId` key (len = 5,
        // sentinel-marked — see that constructor's doc comment) with
        // coincidentally identical `bytes`/`variant` still hash/compare
        // distinctly.
        return std.hash.Wyhash.hash((@as(u64, k.variant) << 8) | @as(u64, k.len), k.slice());
    }
    pub fn eql(_: KeyContext, a: Key, b: Key) bool {
        return a.variant == b.variant and a.len == b.len and std.mem.eql(u8, a.slice(), b.slice());
    }
};

const RegionMap = std.HashMap(Key, PixelRect, KeyContext, std.hash_map.default_max_load_percentage);

/// One item to place, before pixels are known — generic over payload so the
/// packer isn't tied to glyphs specifically.
fn ShelfPacker(comptime Payload: type) type {
    return struct {
        pub const Item = struct { w: u32, h: u32, payload: Payload };
        const Placement = struct { rect: PixelRect, payload: Payload };

        /// Greedy shelf/row packer: items are placed left-to-right on the
        /// current shelf; when an item wouldn't fit the remaining width, a
        /// new shelf starts below the tallest item seen on the current one.
        /// All bitmap-font glyphs are the same cell size today, so this
        /// degenerates to a uniform grid — but nothing here assumes that,
        /// so mixed-size variants (future subpixel rasterizations, or a
        /// non-monospace font) pack correctly too.
        fn pack(
            allocator: Allocator,
            items: []const Item,
            max_width: u32,
        ) ![]Placement {
            var placements = try allocator.alloc(Placement, items.len);
            errdefer allocator.free(placements);

            const PAD: u32 = 1; // guards against bleed if filtering ever changes
            var shelf_x: u32 = 0;
            var shelf_y: u32 = 0;
            var shelf_h: u32 = 0;

            for (items, 0..) |item, i| {
                if (shelf_x + item.w + PAD > max_width) {
                    shelf_x = 0;
                    shelf_y += shelf_h + PAD;
                    shelf_h = 0;
                }
                placements[i] = .{
                    .rect = .{ .x = shelf_x, .y = shelf_y, .w = item.w, .h = item.h },
                    .payload = item.payload,
                };
                shelf_x += item.w + PAD;
                shelf_h = @max(shelf_h, item.h);
            }
            return placements;
        }
    };
}

pub const Atlas = struct {
    allocator: Allocator,
    width: u32,
    height: u32,
    /// R8, row-major, `width * height` bytes.
    pixels: []u8,
    regions: RegionMap,
    fallback: PixelRect,
    /// Shelf cursor for `insertGlyph`'s dynamic growth (platform-shaping
    /// glyphs, discovered at paint time rather than known upfront like the
    /// static bitmap-font set `build()` packs). Starts at the bottom of
    /// whatever `build()` already packed, so canonical and platform glyphs
    /// coexist in one atlas without overlapping.
    next_shelf_x: u32 = 0,
    next_shelf_y: u32 = 0,
    next_shelf_h: u32 = 0,

    /// Builds the atlas from every printable-ASCII character the bitmap
    /// font has real coverage for (`font.hasGlyph`), plus one shared region
    /// for the font's fallback glyph (used for anything outside that
    /// range — mirrors `font.glyph`'s own fallback behavior, see
    /// `lookup` below). `max_width` bounds the shelf packer; height grows
    /// to fit.
    pub fn build(allocator: Allocator, max_width: u32) !Atlas {
        const GW = font.GLYPH_W;
        const GH = font.GLYPH_H;

        const Payload = struct { key: Key, rows: font.Rows };
        const Packer = ShelfPacker(Payload);

        var items: std.ArrayList(Packer.Item) = .empty;
        defer items.deinit(allocator);

        // Fallback glyph first (always present, key = zero-length "").
        try items.append(allocator, .{ .w = GW, .h = GH, .payload = .{ .key = Key{ .len = 0 }, .rows = font.glyph("\x00") } });

        var ch: u21 = 0x20;
        while (ch <= 0x7E) : (ch += 1) {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(ch, &buf) catch unreachable;
            const s = buf[0..n];
            if (!font.hasGlyph(s)) continue;
            try items.append(allocator, .{ .w = GW, .h = GH, .payload = .{ .key = Key.make(s, 0), .rows = font.glyph(s) } });
        }

        const placements = try Packer.pack(allocator, items.items, max_width);
        defer allocator.free(placements);

        var height: u32 = 0;
        for (placements) |p| height = @max(height, p.rect.y + p.rect.h);
        height = @max(height, 1);

        const pixels = try allocator.alloc(u8, @as(usize, max_width) * @as(usize, height));
        @memset(pixels, 0);

        var regions = RegionMap.init(allocator);
        errdefer regions.deinit();

        var fallback: PixelRect = .{ .x = 0, .y = 0, .w = GW, .h = GH };
        for (placements) |p| {
            blitGlyph(pixels, max_width, p.rect, p.payload.rows);
            if (p.payload.key.len == 0) {
                fallback = p.rect;
            } else {
                try regions.put(p.payload.key, p.rect);
            }
        }

        return .{
            .allocator = allocator,
            .width = max_width,
            .height = height,
            .pixels = pixels,
            .regions = regions,
            .fallback = fallback,
            .next_shelf_x = 0,
            .next_shelf_y = height, // start a fresh shelf below everything build() packed
            .next_shelf_h = 0,
        };
    }

    pub fn deinit(self: *Atlas) void {
        self.allocator.free(self.pixels);
        self.regions.deinit();
    }

    /// Insert an arbitrary alpha-only glyph bitmap (platform-shaping path —
    /// see `text_stack.PlatformStack.rasterizeGlyph`) under `key`
    /// (`Key.forGlyphId`, which — unlike `build()`'s codepoint-keyed
    /// entries — stores a platform glyph id and a real subpixel `variant`,
    /// per `text_stack.SubpixelVariant`). Grows the backing pixel buffer
    /// (a realloc + shift, not a resize-in-place — atlas height only ever
    /// grows) if `bitmap` doesn't fit on the current shelf. Idempotent: a
    /// key already present is left untouched and its existing region
    /// returned, so repeatedly "inserting" the same (glyph_id, variant)
    /// pair every frame — the common case, since `scene.zig` calls this
    /// once per glyph instance — is a cheap hash lookup, not a re-blit.
    pub fn insertGlyph(self: *Atlas, key: Key, width: u32, height: u32, bitmap: []const u8) !PixelRect {
        if (self.regions.get(key)) |existing| return existing;
        if (width == 0 or height == 0) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };

        const PAD: u32 = 1;
        if (self.next_shelf_x + width + PAD > self.width) {
            self.next_shelf_x = 0;
            self.next_shelf_y += self.next_shelf_h + PAD;
            self.next_shelf_h = 0;
        }
        const needed_height = self.next_shelf_y + height;
        if (needed_height > self.height) {
            const new_pixels = try self.allocator.alloc(u8, @as(usize, self.width) * @as(usize, needed_height));
            @memset(new_pixels, 0);
            @memcpy(new_pixels[0 .. @as(usize, self.width) * @as(usize, self.height)], self.pixels);
            self.allocator.free(self.pixels);
            self.pixels = new_pixels;
            self.height = needed_height;
        }

        const rect = PixelRect{ .x = self.next_shelf_x, .y = self.next_shelf_y, .w = width, .h = height };
        var row: u32 = 0;
        while (row < height) : (row += 1) {
            const src = bitmap[row * width .. row * width + width];
            const dst_start = (rect.y + row) * self.width + rect.x;
            @memcpy(self.pixels[dst_start .. dst_start + width], src);
        }

        self.next_shelf_x += width + PAD;
        self.next_shelf_h = @max(self.next_shelf_h, height);

        try self.regions.put(key, rect);
        return rect;
    }

    /// `insertGlyph`'s region, normalized to [0,1] UV space.
    pub fn lookupUvFor(self: *const Atlas, key: Key) ?UvRect {
        const r = self.regions.get(key) orelse return null;
        const w: f32 = @floatFromInt(self.width);
        const h: f32 = @floatFromInt(self.height);
        return .{
            .u0 = @as(f32, @floatFromInt(r.x)) / w,
            .v0 = @as(f32, @floatFromInt(r.y)) / h,
            .u1 = @as(f32, @floatFromInt(r.x + r.w)) / w,
            .v1 = @as(f32, @floatFromInt(r.y + r.h)) / h,
        };
    }

    fn blitGlyph(pixels: []u8, stride: u32, rect: PixelRect, rows: font.Rows) void {
        for (rows, 0..) |row, gy| {
            for (row, 0..) |ink, gx| {
                if (ink != 'X') continue;
                const px = rect.x + @as(u32, @intCast(gx));
                const py = rect.y + @as(u32, @intCast(gy));
                pixels[py * stride + px] = 255;
            }
        }
    }

    /// Pixel-space region for a character, falling back to the shared
    /// fallback-glyph region for anything not covered — same semantics as
    /// `font.glyph`/`font.hasGlyph`.
    pub fn lookup(self: *const Atlas, ch: []const u8) PixelRect {
        return self.regions.get(Key.make(ch, 0)) orelse self.fallback;
    }

    /// `lookup`, normalized to [0,1] UV space for a vertex/instance buffer.
    pub fn lookupUv(self: *const Atlas, ch: []const u8) UvRect {
        const r = self.lookup(ch);
        const w: f32 = @floatFromInt(self.width);
        const h: f32 = @floatFromInt(self.height);
        return .{
            .u0 = @as(f32, @floatFromInt(r.x)) / w,
            .v0 = @as(f32, @floatFromInt(r.y)) / h,
            .u1 = @as(f32, @floatFromInt(r.x + r.w)) / w,
            .v1 = @as(f32, @floatFromInt(r.y + r.h)) / h,
        };
    }
};

// ── Tests ──────────────────────────────────────────────────────────

const testing = std.testing;

test "atlas packs every printable-ASCII glyph the font covers, plus fallback" {
    var atlas = try Atlas.build(testing.allocator, 128);
    defer atlas.deinit();

    try testing.expect(atlas.width == 128);
    try testing.expect(atlas.height > 0);

    // 'A' must have real, distinct coverage.
    const a_rect = atlas.lookup("A");
    try testing.expect(a_rect.w == font.GLYPH_W);
    try testing.expect(a_rect.h == font.GLYPH_H);

    // An uncovered codepoint falls back to the shared fallback region.
    const fallback_rect = atlas.lookup("\u{1F600}");
    try testing.expectEqual(atlas.fallback.x, fallback_rect.x);
    try testing.expectEqual(atlas.fallback.y, fallback_rect.y);
}

test "atlas pixels: 'A' region actually contains ink matching font.glyph" {
    var atlas = try Atlas.build(testing.allocator, 128);
    defer atlas.deinit();

    const rect = atlas.lookup("A");
    const rows = font.glyph("A");
    for (rows, 0..) |row, gy| {
        for (row, 0..) |ink, gx| {
            const px = rect.x + @as(u32, @intCast(gx));
            const py = rect.y + @as(u32, @intCast(gy));
            const v = atlas.pixels[py * atlas.width + px];
            if (ink == 'X') {
                try testing.expectEqual(@as(u8, 255), v);
            } else {
                try testing.expectEqual(@as(u8, 0), v);
            }
        }
    }
}

test "no two distinct glyph regions overlap" {
    var atlas = try Atlas.build(testing.allocator, 64); // narrow: forces multiple shelves
    defer atlas.deinit();

    var seen: std.ArrayList(PixelRect) = .empty;
    defer seen.deinit(testing.allocator);

    var it = atlas.regions.valueIterator();
    while (it.next()) |rect| {
        for (seen.items) |other| {
            const overlap_x = rect.x < other.x + other.w and other.x < rect.x + rect.w;
            const overlap_y = rect.y < other.y + other.h and other.y < rect.y + rect.h;
            try testing.expect(!(overlap_x and overlap_y));
        }
        try seen.append(testing.allocator, rect.*);
    }
}

test "lookupUv returns normalized coordinates within [0,1]" {
    var atlas = try Atlas.build(testing.allocator, 128);
    defer atlas.deinit();

    const uv = atlas.lookupUv("A");
    try testing.expect(uv.u0 >= 0 and uv.u0 <= 1);
    try testing.expect(uv.v0 >= 0 and uv.v0 <= 1);
    try testing.expect(uv.u1 > uv.u0);
    try testing.expect(uv.v1 > uv.v0);
}

test "insertGlyph adds a platform glyph without colliding with codepoint entries" {
    var atlas = try Atlas.build(testing.allocator, 128);
    defer atlas.deinit();
    const before_height = atlas.height;

    const bitmap = [_]u8{ 255, 255, 128, 0 }; // 2x2
    const key = Key.forGlyphId(42, 0);
    const rect = try atlas.insertGlyph(key, 2, 2, &bitmap);

    try testing.expectEqual(@as(u32, 2), rect.w);
    try testing.expectEqual(@as(u32, 2), rect.h);
    try testing.expect(rect.y >= before_height); // packed below the codepoint shelf, not overlapping it

    // Idempotent: inserting the same key again returns the same region,
    // not a second copy.
    const rect2 = try atlas.insertGlyph(key, 2, 2, &bitmap);
    try testing.expectEqual(rect.x, rect2.x);
    try testing.expectEqual(rect.y, rect2.y);

    // Pixels actually landed where the region says.
    try testing.expectEqual(@as(u8, 255), atlas.pixels[rect.y * atlas.width + rect.x]);
    try testing.expectEqual(@as(u8, 0), atlas.pixels[(rect.y + 1) * atlas.width + rect.x + 1]);
}

test "insertGlyph with distinct variants for the same glyph_id are distinct regions" {
    var atlas = try Atlas.build(testing.allocator, 128);
    defer atlas.deinit();

    const bitmap = [_]u8{255};
    const r0 = try atlas.insertGlyph(Key.forGlyphId(7, 0), 1, 1, &bitmap);
    const r1 = try atlas.insertGlyph(Key.forGlyphId(7, 1), 1, 1, &bitmap);

    try testing.expect(r0.x != r1.x or r0.y != r1.y);
}

test "insertGlyph grows the atlas height when the shelf runs out of room" {
    var atlas = try Atlas.build(testing.allocator, 8); // tiny width forces growth quickly
    defer atlas.deinit();

    var i: u32 = 0;
    var last_rect: PixelRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    while (i < 20) : (i += 1) {
        const bitmap = [_]u8{255} ** 16; // 4x4
        last_rect = try atlas.insertGlyph(Key.forGlyphId(100 + i, 0), 4, 4, &bitmap);
    }
    // Must have grown tall enough to fit the last glyph without overlap.
    try testing.expect(atlas.height >= last_rect.y + last_rect.h);
}

test "forGlyphId keys never collide with Key.make codepoint keys" {
    var atlas = try Atlas.build(testing.allocator, 128);
    defer atlas.deinit();

    // 'A' is 0x41 = 65; construct a glyph-id key with the same numeric
    // value to make sure the len-sentinel keeps them distinct.
    const bitmap = [_]u8{255};
    const glyph_rect = try atlas.insertGlyph(Key.forGlyphId(65, 0), 1, 1, &bitmap);
    const codepoint_rect = atlas.lookup("A");

    try testing.expect(glyph_rect.x != codepoint_rect.x or glyph_rect.y != codepoint_rect.y);
}
