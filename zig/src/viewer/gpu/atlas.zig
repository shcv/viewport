//! R8 coverage for bitmap characters, shaped glyphs and icons. Each shelf
//! grows to its tallest image. Coordinates stay in pixels while packing and
//! normalize only when all layers have finished adding to the same texture.

const std = @import("std");
const Allocator = std.mem.Allocator;
const font = @import("../font.zig");

/// A packed region in atlas pixel space.
pub const PixelRect = struct {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
    bearing_x: f32 = 0,
    bearing_y: f32 = 0,
};

/// Normalized ([0,1]) UV rect, ready for a vertex/instance buffer.
pub const UvRect = struct { u0: f32, v0: f32, u1: f32, v1: f32 };

/// Part of a shape, in pixels from the top left of its element.
pub const Piece = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    /// Its coverage. That has one more pixel on each side. Null: all covered.
    key: ?Key,
};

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

    /// Size, weight and slant of a platform glyph, 0 for the bitmap font.
    style: u64 = 0,

    pub fn make(ch: []const u8, variant: u8) Key {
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
    pub fn forGlyphId(glyph_id: u32, variant: u8, size: f32, look: u32) Key {
        var k: Key = .{ .len = 5, .variant = variant, .style = @as(u64, look) << 32 | @as(u32, @bitCast(size)) };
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
        return std.hash.Wyhash.hash(k.style ^ (@as(u64, k.variant) << 56 | @as(u64, k.len) << 48), k.slice());
    }
    pub fn eql(_: KeyContext, a: Key, b: Key) bool {
        return a.style == b.style and a.variant == b.variant and a.len == b.len and std.mem.eql(u8, a.slice(), b.slice());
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
    /// The shapes of the last few scenes, by hash. The coverage of older ones
    /// makes room for that of new ones, for shapes that change all the time.
    shapes: std.AutoHashMapUnmanaged(u64, Drawn) = .empty,
    /// The letters of texts drawn lately, by hash. See `Run`.
    runs: std.AutoHashMapUnmanaged(u64, Run) = .empty,
    /// How many runs there may be before old ones are dropped.
    most_runs: u32 = 1024,
    /// Off to work out each text again, for tests.
    keep_runs: bool = true,
    spare_tiles: std.ArrayList(PixelRect) = .empty,
    tiles: u32 = 0,
    scene: u32 = 0,
    fallback: PixelRect,
    /// Changes only when pixels or texture dimensions change.
    revision: u32 = 1,
    source: ?*const anyopaque = null,
    invalidate: bool = false,
    /// Shelf cursor for `insertGlyph`'s dynamic growth (platform-shaping
    /// glyphs, discovered at paint time rather than known upfront like the
    /// static bitmap-font set `build()` packs). Starts at the bottom of
    /// whatever `build()` already packed, so canonical and platform glyphs
    /// coexist in one atlas without overlapping.
    next_shelf_x: u32 = 0,
    next_shelf_y: u32 = 0,
    next_shelf_h: u32 = 0,
    const max_height = 4096;
    const max_regions = 65536;
    /// Shapes cannot take the place that text needs.
    const max_tiles = 2400;
    /// With the pixel around it.
    pub const tile_size = 34;

    /// A text in one style, shaped and with its letters in the atlas. The same
    /// text gives the same letters, so nothing has to be tracked to keep it.
    pub const Run = struct {
        letters: []const Letter,
        colored: []const Colored = &.{},
        /// In layout units.
        advance: f32,
        baseline: ?f32,
        scene: u32,

        /// In target pixels, from the whole pixel of the start and the baseline.
        pub const Letter = struct { x: f32, y: f32, key: Key, at: PixelRect };

        /// A letter in color, where a picture is its number.
        pub const Colored = struct { x: f32, y: f32, w: f32, h: f32, picture: u32 };
    };

    const Drawn = struct { pieces: []const Piece, scene: u32 };

    /// Builds the atlas from every printable-ASCII character the bitmap
    /// font has real coverage for (`font.hasGlyph`), plus one shared region
    /// for the font's fallback glyph (used for anything outside that
    /// range — mirrors `font.glyph`'s own fallback behavior, see
    /// `lookup` below). `max_width` bounds the shelf packer; height grows
    /// to fit.
    pub fn build(allocator: Allocator, max_width: u32) !Atlas {
        const GW = font.GLYPH_W;
        const GH = font.GLYPH_H;
        if (max_width < GW or max_width > 8192) return error.InvalidAtlasWidth;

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
        errdefer allocator.free(pixels);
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
        var it = self.shapes.valueIterator();
        while (it.next()) |shape| self.allocator.free(shape.pieces);
        self.shapes.deinit(self.allocator);
        self.dropRuns(null);
        self.runs.deinit(self.allocator);
        self.spare_tiles.deinit(self.allocator);
    }

    /// Glyph IDs are local to a text engine. A reset must happen between
    /// scenes, when there are no outstanding UVs from the previous atlas.
    pub fn begin(self: *Atlas, source: ?*const anyopaque) !void {
        if (self.invalidate or self.source != source and self.revision > 1) try self.reset();
        self.source = source;
        self.scene +%= 1;
        if (self.runs.count() > self.most_runs) {
            self.dropRuns(60);
            self.most_runs = @max(1024, 2 * self.runs.count());
        }
        var it = self.shapes.iterator();
        while (it.next()) |shape| if (self.scene -% shape.value_ptr.scene > 4) {
            for (shape.value_ptr.pieces) |piece| if (piece.key) |key| {
                const tile = self.regions.fetchRemove(key) orelse continue;
                try self.spare_tiles.append(self.allocator, tile.value);
            };
            self.allocator.free(shape.value_ptr.pieces);
            // Removing does not move the others.
            self.shapes.removeByPtr(shape.key_ptr);
        };
    }

    pub fn reset(self: *Atlas) !void {
        var fresh = try build(self.allocator, self.width);
        fresh.revision = self.revision +% 1;
        fresh.source = self.source;
        fresh.keep_runs = self.keep_runs;
        self.deinit();
        self.* = fresh;
    }

    /// Those not drawn in this many scenes, or all.
    fn dropRuns(self: *Atlas, age: ?u32) void {
        var it = self.runs.iterator();
        while (it.next()) |e| if (age == null or self.scene -% e.value_ptr.scene > age.?) {
            self.allocator.free(e.value_ptr.letters);
            self.allocator.free(e.value_ptr.colored);
            // Removing by pointer leaves the others where they are.
            self.runs.removeByPtr(e.key_ptr);
        };
    }

    pub fn findRun(self: *Atlas, hash: u64) ?Run {
        const run = self.runs.getPtr(hash) orelse return null;
        run.scene = self.scene;
        return run.*;
    }

    /// Copies the letters.
    pub fn insertRun(self: *Atlas, hash: u64, run: Run) !void {
        try self.runs.ensureUnusedCapacity(self.allocator, 1);
        var own = run;
        own.letters = try self.allocator.dupe(Run.Letter, run.letters);
        errdefer self.allocator.free(own.letters);
        own.colored = try self.allocator.dupe(Run.Colored, run.colored);
        own.scene = self.scene;
        self.runs.putAssumeCapacityNoClobber(hash, own);
    }

    /// Remember how to draw a shape. Takes ownership of the pieces.
    pub fn insertShape(self: *Atlas, hash: u64, pieces: []const Piece) !void {
        errdefer self.allocator.free(pieces);
        try self.shapes.put(self.allocator, hash, .{ .pieces = pieces, .scene = self.scene });
    }

    /// How to draw a shape, if it was drawn lately. It is then kept for longer.
    pub fn shapePieces(self: *Atlas, hash: u64) ?[]const Piece {
        const shape = self.shapes.getPtr(hash) orelse return null;
        shape.scene = self.scene;
        return shape.pieces;
    }

    /// Coverage of part of a shape, at most `tile_size` in both directions. All
    /// take the same room, so that any other can use it later.
    pub fn insertTile(self: *Atlas, key: Key, width: u32, height: u32, bitmap: []const u8) !void {
        if (self.regions.contains(key)) return;
        var rect = self.spare_tiles.pop() orelse new: {
            if (self.tiles >= max_tiles) return error.AtlasFull;
            self.tiles += 1;
            break :new try self.room(tile_size, tile_size);
        };
        rect.w = width;
        rect.h = height;
        self.write(rect, bitmap);
        try self.regions.put(key, rect);
    }

    pub fn insertGlyph(self: *Atlas, key: Key, width: u32, height: u32, bitmap: []const u8) !PixelRect {
        return self.insert(key, width, height, bitmap, 0, 0);
    }

    /// Remember bearings and even empty glyphs (spaces) to avoid fetching
    /// coverage from the rasterizer for every occurrence on every frame.
    pub fn insert(self: *Atlas, key: Key, width: u32, height: u32, bitmap: []const u8, bearing_x: f32, bearing_y: f32) !PixelRect {
        if (self.regions.get(key)) |existing| return existing;
        if (self.regions.count() >= max_regions) return error.AtlasFull;
        if (width == 0 or height == 0) {
            const empty: PixelRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
            try self.regions.put(key, empty);
            return empty;
        }
        if (width > self.width or height > max_height or height > bitmap.len / width) return error.InvalidGlyphSize;
        var rect = try self.room(width, height);
        rect.bearing_x = bearing_x;
        rect.bearing_y = bearing_y;
        self.write(rect, bitmap);
        try self.regions.put(key, rect);
        return rect;
    }

    /// The next free place.
    fn room(self: *Atlas, width: u32, height: u32) !PixelRect {
        const PAD: u32 = 1;
        if (self.next_shelf_x + width > self.width) {
            self.next_shelf_x = 0;
            self.next_shelf_y += self.next_shelf_h + PAD;
            self.next_shelf_h = 0;
        }
        const needed_height = self.next_shelf_y + height;
        if (needed_height > max_height) return error.AtlasFull;
        if (needed_height > self.height) {
            const new_height = @min(max_height, @max(self.height * 2, needed_height));
            const old_len = self.pixels.len;
            self.pixels = try self.allocator.realloc(self.pixels, @as(usize, self.width) * new_height);
            @memset(self.pixels[old_len..], 0);
            self.height = new_height;
        }

        const rect = PixelRect{ .x = self.next_shelf_x, .y = self.next_shelf_y, .w = width, .h = height };
        self.next_shelf_x += width + PAD;
        self.next_shelf_h = @max(self.next_shelf_h, height);
        return rect;
    }

    fn write(self: *Atlas, rect: PixelRect, bitmap: []const u8) void {
        for (0..rect.h) |row| {
            const at = (rect.y + row) * self.width + rect.x;
            @memcpy(self.pixels[at..][0..rect.w], bitmap[row * rect.w ..][0..rect.w]);
        }
        self.revision +%= 1;
    }

    /// `insertGlyph`'s region, normalized to [0,1] UV space.
    pub fn lookupUvFor(self: *const Atlas, key: Key) ?UvRect {
        return self.uvOf(self.regions.get(key) orelse if (key.len <= 4) self.fallback else return null);
    }

    pub fn uvOf(self: *const Atlas, r: PixelRect) UvRect {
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
    const key = Key.forGlyphId(42, 0, 14, 400);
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
    const r0 = try atlas.insertGlyph(Key.forGlyphId(7, 0, 14, 400), 1, 1, &bitmap);
    const r1 = try atlas.insertGlyph(Key.forGlyphId(7, 1, 14, 400), 1, 1, &bitmap);

    try testing.expect(r0.x != r1.x or r0.y != r1.y);
}

test "insertGlyph grows the atlas height when the shelf runs out of room" {
    var atlas = try Atlas.build(testing.allocator, 8); // tiny width forces growth quickly
    defer atlas.deinit();

    var i: u32 = 0;
    var last_rect: PixelRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    while (i < 20) : (i += 1) {
        const bitmap = [_]u8{255} ** 16; // 4x4
        last_rect = try atlas.insertGlyph(Key.forGlyphId(100 + i, 0, 14, 400), 4, 4, &bitmap);
    }
    // Must have grown tall enough to fit the last glyph without overlap.
    try testing.expect(atlas.height >= last_rect.y + last_rect.h);
}

test "one glyph at two sizes or weights gets separate regions" {
    var atlas = try Atlas.build(std.testing.allocator, 128);
    defer atlas.deinit();
    const bitmap = [_]u8{255} ** 4;
    const small = try atlas.insertGlyph(Key.forGlyphId(7, 0, 14, 400), 1, 1, &bitmap);
    const large = try atlas.insertGlyph(Key.forGlyphId(7, 0, 28, 400), 2, 2, &bitmap);
    const bold = try atlas.insertGlyph(Key.forGlyphId(7, 0, 14, 700), 1, 2, &bitmap);
    try std.testing.expectEqual(@as(u32, 1), small.w);
    try std.testing.expectEqual(@as(u32, 2), large.w);
    try std.testing.expectEqual(@as(u32, 2), bold.h);
}

test "forGlyphId keys never collide with Key.make codepoint keys" {
    var atlas = try Atlas.build(testing.allocator, 128);
    defer atlas.deinit();

    // 'A' is 0x41 = 65; construct a glyph-id key with the same numeric
    // value to make sure the len-sentinel keeps them distinct.
    const bitmap = [_]u8{255};
    const glyph_rect = try atlas.insertGlyph(Key.forGlyphId(65, 0, 14, 400), 1, 1, &bitmap);
    const codepoint_rect = atlas.lookup("A");

    try testing.expect(glyph_rect.x != codepoint_rect.x or glyph_rect.y != codepoint_rect.y);
}

test "empty glyphs cost no pixels and a new text source invalidates old bearings" {
    var atlas = try Atlas.build(testing.allocator, 128);
    defer atlas.deinit();
    var engines = [_]u8{ 1, 2 };
    try atlas.begin(&engines[0]);
    const before = atlas.revision;
    const space = Key.forGlyphId(4, 0, 16, 400);
    _ = try atlas.insertGlyph(space, 0, 0, &.{});
    try testing.expect(atlas.regions.contains(space));
    try testing.expectEqual(before, atlas.revision);
    const key = Key.forGlyphId(5, 1, 16, 700);
    _ = try atlas.insert(key, 1, 1, &.{255}, -1, 12);
    const rev = atlas.revision;
    try atlas.begin(&engines[0]);
    try testing.expectEqual(@as(f32, -1), atlas.regions.get(key).?.bearing_x);
    try atlas.begin(&engines[1]);
    try testing.expect(atlas.revision != rev and !atlas.regions.contains(key));
}
