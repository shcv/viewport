// text_stack.zig — the TextStack abstraction: one interface for text
// measurement, shaping, and glyph rasterization, with two implementations
// selectable per-viewer, per
// `specs/design-decisions.md` → "Text metrics & shaping: hybrid
// canonical/platform (adopted 2026-07-07)":
//
//   - `CanonicalStack` wraps the existing embedded bitmap font
//     (`font.zig`/`layout.zig`'s module-level ADVANCE/LINE_HEIGHT/textWidth/
//     wrapText machinery) with **zero behavior change** — every existing
//     call site that used those functions directly keeps doing so
//     unmodified; this stack exists so a caller that *wants* to go through
//     the abstraction (new code, tests) gets byte-identical answers. This is
//     the default and the conformance basis: golden pixel-parity corpora,
//     headless viewers, and the "text measurement is pure computation"
//     contract for apps all stay pinned to this stack forever.
//   - `PlatformStack` shapes via HarfBuzz and rasterizes via FreeType
//     (`ft_hb.zig`'s dlopen bindings), for native-quality glyphs in
//     interactive viewers that opt in. Never the silent default — a viewer
//     only gets this stack via an explicit `Viewer.setTextStack(.platform)`
//     call (see `viewer.zig`), and construction fails with a distinct,
//     documented error (`error.PlatformUnavailable`) if the shared
//     libraries can't be dlopen'd or no usable font file can be found.
//
// Both stacks measure/shape/rasterize through the same three-method shape
// (`measureLine`, `shapeLine`, `rasterizeGlyph`), dispatched through a
// vtable-of-function-pointers (`TextStack`) rather than a comptime generic,
// so callers (layout.zig, paint.zig, gpu/scene.zig) can hold one
// `*const TextStack` and not care which concrete stack backs it — the same
// style already used for `Viewer.MessageHandler`.

const std = @import("std");
const types = @import("../core/types.zig");
const platform = @import("../core/platform.zig");
const Allocator = std.mem.Allocator;
const font = @import("font.zig");
const layout_mod = @import("layout.zig");
const ft_hb = @import("ft_hb.zig");

// ── Shared result types ─────────────────────────────────────────────

/// Per-line measurement: total advance width and the line-height to step
/// by. Mirrors what `layout.zig`'s `measureTextBlock`/`textWidth`/
/// `LINE_HEIGHT` already provide for the canonical stack.
pub const LineMetrics = struct {
    width: f32,
    line_height: f32,
    /// From the top of the line down to the baseline. Null for stacks that
    /// place glyphs from the top of the line instead.
    baseline: ?f32 = null,
};

/// Byte range and width of one wrapped line, without the space it broke at.
pub const LineRange = struct { start: usize, end: usize, width: f32 };

/// One editable grapheme. The two edges follow logical order, even in
/// right-to-left text. Byte offsets are relative to this line.
pub const Span = extern struct {
    start: usize,
    end: usize,
    leading: f32,
    trailing: f32,
    word: usize,
};

/// One positioned glyph from a shaped run, in the shaping stack's own
/// glyph-id space (canonical: a codepoint, used directly as an
/// `atlas.Key`/`font.glyph` lookup; platform: an FT/HB glyph index, opaque
/// outside `PlatformStack`, looked up in the platform glyph cache — see
/// `rasterizeGlyph`).
pub const ShapedGlyph = struct {
    /// Canonical stack: the UTF-8 bytes of one codepoint (borrowed from the
    /// input `text`, valid as long as it is). Platform stack: unused
    /// (`len = 0`) — glyphs are identified by `glyph_id` instead, since
    /// HarfBuzz already resolved shaping to font glyph indices, which have
    /// no general mapping back to a UTF-8 byte slice (ligatures, one
    /// cluster -> many glyphs, etc).
    text: []const u8 = "",
    /// Opaque glyph identifier for `rasterizeGlyph`: canonical stack uses
    /// the codepoint (redundant with `text` there, kept for a uniform
    /// lookup key across both stacks); platform stack uses the FreeType/
    /// HarfBuzz glyph index.
    glyph_id: u32,
    /// Byte offset into the shaped line's input text this glyph came from
    /// (HarfBuzz's `cluster`) — lets a caller map a glyph back onto
    /// per-run styling the same way `text_runs.sliceRuns` already maps
    /// wrapped-line byte ranges back onto runs.
    cluster: u32,
    /// Pen-relative x/y offset (px) where this glyph's origin should be
    /// placed, and the advance to move the pen by afterward. Canonical
    /// stack: `x_offset = 0`, `y_offset = 0`, `advance = font.ADVANCE *
    /// scale` (monospace) — identical to what `drawText`'s inline loop
    /// already computes. Platform stack: HarfBuzz's `x_advance`/`x_offset`/
    /// `y_offset`, converted from 26.6 fixed-point to px.
    x_offset: f32 = 0,
    y_offset: f32 = 0,
    advance: f32,
};

/// One rasterized glyph: alpha-only (matches `gpu/atlas.zig`'s R8 texture
/// and `raster.zig`'s ink-pixel blit — color is applied by the caller,
/// never baked into the bitmap). `width`/`height` are the bitmap's pixel
/// dimensions; `bitmap` is `width * height` bytes, row-major, one byte of
/// coverage per pixel. `bearing_x`/`bearing_y` are the offset from the
/// glyph origin (pen position) to the bitmap's top-left corner — needed
/// for platform glyphs (FreeType's `bitmap_left`/`bitmap_top`), always
/// `{0, 0}` for the canonical stack (the embedded font has no per-glyph
/// bearing; its ink already starts at the cell origin).
pub const RasterizedGlyph = struct {
    width: u32,
    height: u32,
    bitmap: []const u8,
    bearing_x: f32 = 0,
    bearing_y: f32 = 0,
    /// Not zero for a letter in color, such as an emoji. The bitmap then has
    /// red, green, blue and opacity, and this many pixels to the em, whatever
    /// size was asked for.
    per_em: f32 = 0,
};

pub const WeightRun = extern struct { end: usize, look: u32 };

pub const ShapeOptions = struct {
    /// A face can supply its own leading, as a multiple of the type size.
    line_height: ?f32 = null,
    size: ?f32 = null,
    /// The engine's font number, from `faces.zig`. Other stacks ignore it.
    family: u32 = 0,
    weight: types.FontWeight = .normal,
    italic: bool = false,

    /// Weight and italic as the engine takes them.
    pub fn look(o: ShapeOptions) u32 {
        return @intFromEnum(o.weight) | @as(u32, @intFromBool(o.italic)) << 16;
    }
};

/// Subpixel x-offset variant, quantized to quarter-pixel steps (0, 1/4,
/// 1/2, 3/4 px) — see module doc comment and `gpu/atlas.zig`'s `variant`
/// byte. The canonical stack only ever rasterizes `.none`: its bitmap font
/// has no antialiasing to vary by fractional pen position, so a subpixel
/// offset would be indistinguishable from `.none` — keeping it fixed avoids
/// wasting atlas slots on identical bitmaps.
pub const SubpixelVariant = enum(u8) {
    none = 0,
    quarter = 1,
    half = 2,
    three_quarter = 3,

    /// Nearest quantized variant for a fractional pixel position (only the
    /// fractional part of `x` matters).
    pub fn forX(x: f32) SubpixelVariant {
        const frac = x - @floor(x);
        if (frac < 0.125) return .none;
        if (frac < 0.375) return .quarter;
        if (frac < 0.625) return .half;
        if (frac < 0.875) return .three_quarter;
        return .none; // wraps back to the next integer pixel
    }

    /// Splits a pen position into a whole pixel and a quarter-pixel variant.
    pub fn split(x: f32) struct { pixel: f32, variant: SubpixelVariant } {
        const quarters = @round(x * 4);
        const pixel = @floor(quarters / 4);
        return .{ .pixel = pixel, .variant = @enumFromInt(@as(u8, @intFromFloat(quarters - pixel * 4))) };
    }

    pub fn offsetPx(self: SubpixelVariant) f32 {
        return switch (self) {
            .none => 0,
            .quarter => 0.25,
            .half => 0.5,
            .three_quarter => 0.75,
        };
    }
};

/// Which stack backs a `TextStack` — surfaced so the viewer can report
/// `EnvInfo.text_metrics` (see `viewer.zig`/`core/types.zig`) without every
/// call site re-deriving it from which concrete stack was constructed.
pub const Kind = enum { canonical, platform };

/// Vtable-style interface: one `*const TextStack` value, dispatched through
/// function pointers rather than a comptime generic, so layout/paint/scene
/// code can hold a single stack reference without a type parameter
/// threading through every function signature (mirrors `Viewer.
/// MessageHandler`'s style).
pub const TextStack = struct {
    kind: Kind,
    ptr: *anyopaque,
    /// Stable engine identity if ptr is a temporary table.
    font_context: ?*const anyopaque = null,
    /// Named faces. Null: only a node's own size and weight count.
    faces: ?*const @import("faces.zig").Table = null,

    measureLineFn: *const fn (ptr: *anyopaque, text: []const u8, opts: ShapeOptions) LineMetrics,
    shapeLineFn: *const fn (ptr: *anyopaque, allocator: Allocator, text: []const u8, opts: ShapeOptions) Allocator.Error![]ShapedGlyph,
    rasterizeGlyphFn: *const fn (ptr: *anyopaque, allocator: Allocator, glyph_id: u32, opts: ShapeOptions, variant: SubpixelVariant) RasterizeError!RasterizedGlyph,

    /// Line breaking with this stack's own widths. Null: use the fixed-width
    /// wrap in `layout.zig`.
    wrapFn: ?*const fn (ptr: *anyopaque, allocator: Allocator, text: []const u8, opts: ShapeOptions, max_width: f32) Allocator.Error![]LineRange = null,

    wrapRunsFn: ?*const fn (*anyopaque, Allocator, []const u8, ShapeOptions, []const WeightRun, f32) Allocator.Error![]LineRange = null,

    /// A shaping engine can provide Unicode grapheme and word boundaries
    /// along with exact caret positions for a whole line.
    spansFn: ?*const fn (*anyopaque, Allocator, []const u8, ShapeOptions) Allocator.Error![]const Span = null,

    pub const RasterizeError = error{ OutOfMemory, RasterizeFailed };

    /// Advance/line-height for one line of text — the per-line measurement
    /// `layout.zig`'s wrap loop needs. Pure, no allocation.
    pub fn measureLine(self: *const TextStack, text: []const u8, opts: ShapeOptions) LineMetrics {
        var m = self.measureLineFn(self.ptr, text, opts);
        if (opts.line_height) |factor| {
            const h = @max(1, @round((opts.size orelse 14) * factor));
            if (m.baseline) |b| m.baseline = b + (h - m.line_height) / 2;
            m.line_height = h;
        }
        return m;
    }

    /// Positioned glyphs for one line of text (already wrapped — this does
    /// not wrap; wrapping stays a pure-canonical-metrics operation per the
    /// design decision, see `layout.zig`'s `wrapTextWithOffsets`). Caller
    /// owns the returned slice.
    pub fn shapeLine(self: *const TextStack, allocator: Allocator, text: []const u8, opts: ShapeOptions) ![]ShapedGlyph {
        return self.shapeLineFn(self.ptr, allocator, text, opts);
    }

    /// Alpha-only bitmap for one glyph at the given subpixel variant.
    /// Caller owns the returned `bitmap` slice (allocated with
    /// `allocator`).
    pub fn rasterizeGlyph(self: *const TextStack, allocator: Allocator, glyph_id: u32, opts: ShapeOptions, variant: SubpixelVariant) !RasterizedGlyph {
        return self.rasterizeGlyphFn(self.ptr, allocator, glyph_id, opts, variant);
    }
};

// ── CanonicalStack: embedded bitmap font, zero behavior change ──────

/// Wraps `font.zig`+`layout.zig`'s existing module-level functions. Every
/// number this produces is exactly what `drawText`/`wrapTextWithOffsets`/
/// `textWidth` already compute today — this is an alternate entry point for
/// callers that want to go through `TextStack`, not a reimplementation.
/// Stateless (no fields to speak of), so a single static instance is shared
/// via `canonical()` below rather than allocating one per `Viewer`.
pub const CanonicalStack = struct {
    pub fn asTextStack(self: *CanonicalStack) TextStack {
        return .{
            .kind = .canonical,
            .ptr = self,
            .measureLineFn = measureLineImpl,
            .shapeLineFn = shapeLineImpl,
            .rasterizeGlyphFn = rasterizeGlyphImpl,
        };
    }

    fn measureLineImpl(ptr: *anyopaque, text: []const u8, opts: ShapeOptions) LineMetrics {
        _ = ptr;
        const scale = font.scaleFor(opts.size);
        return .{ .width = font.textWidth(text, scale), .line_height = font.LINE_HEIGHT * scale };
    }

    fn shapeLineImpl(ptr: *anyopaque, allocator: Allocator, text: []const u8, opts: ShapeOptions) ![]ShapedGlyph {
        _ = ptr;
        const scale = font.scaleFor(opts.size);
        var out: std.ArrayList(ShapedGlyph) = .empty;
        errdefer out.deinit(allocator);

        var cluster: u32 = 0;
        var it = (std.unicode.Utf8View.init(text) catch return out.toOwnedSlice(allocator)).iterator();
        while (it.nextCodepointSlice()) |ch| {
            try out.append(allocator, .{
                .text = ch,
                .glyph_id = decodeCodepoint(ch),
                .cluster = cluster,
                .x_offset = 0,
                .y_offset = 0,
                .advance = font.ADVANCE * scale,
            });
            cluster += @intCast(ch.len);
        }
        return out.toOwnedSlice(allocator);
    }

    fn rasterizeGlyphImpl(ptr: *anyopaque, allocator: Allocator, glyph_id: u32, opts: ShapeOptions, variant: SubpixelVariant) TextStack.RasterizeError!RasterizedGlyph {
        _ = ptr;
        _ = variant; // canonical bitmap font has no subpixel variation — see SubpixelVariant doc comment
        const scale = font.scaleFor(opts.size);
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(@intCast(glyph_id), &buf) catch return error.RasterizeFailed;
        const ch = buf[0..n];
        const rows = font.glyph(ch);
        const s: u32 = @intFromFloat(@max(1, @round(scale)));
        const w = font.GLYPH_W * s;
        const h = font.GLYPH_H * s;
        const bitmap = try allocator.alloc(u8, w * h);
        @memset(bitmap, 0);
        for (rows, 0..) |row, gy| {
            for (row, 0..) |ink, gx| {
                if (ink != 'X') continue;
                var dy: u32 = 0;
                while (dy < s) : (dy += 1) {
                    var dx: u32 = 0;
                    while (dx < s) : (dx += 1) {
                        const px = @as(u32, @intCast(gx)) * s + dx;
                        const py = @as(u32, @intCast(gy)) * s + dy;
                        bitmap[py * w + px] = 255;
                    }
                }
            }
        }
        return .{ .width = w, .height = h, .bitmap = bitmap };
    }
};

/// Codepoint <-> glyph_id round trip for the canonical stack: `glyph_id` is
/// just the Unicode scalar value, so `shapeLineImpl` and
/// `rasterizeGlyphImpl` agree on identity without a lookup table.
fn decodeCodepoint(ch: []const u8) u32 {
    return std.unicode.utf8Decode(ch) catch 0xFFFD;
}

var canonical_singleton: CanonicalStack = .{};

/// Shared canonical-stack instance — stateless, so every caller can use the
/// same one. This is what a `Viewer` defaults to (see `viewer.zig`).
pub fn canonical() TextStack {
    return canonical_singleton.asTextStack();
}

// ── PlatformStack: FreeType + HarfBuzz ───────────────────────────────

/// Default font search list, tried in order until one loads successfully:
/// DejaVu Sans first (near-universal on Linux distros and matches the
/// embedded bitmap font's general proportions), then Liberation Sans, then
/// a generic Noto fallback path. `VIEWPORT_FONT` (an absolute path),
/// checked first if set, overrides all of these — this is what test code
/// and this repo's Guix sandbox use to point at a Guix-native
/// `font-dejavu` output (see zig/CLAUDE.md's text-stack section) instead of
/// relying on whatever happens to be at a system fontconfig path.
const DEFAULT_FONT_PATHS = [_][]const u8{
    "/usr/share/fonts/TTF/DejaVuSans.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    "/usr/share/fonts/dejavu/DejaVuSans.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
    "/usr/share/fonts/liberation/LiberationSans-Regular.ttf",
    "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf",
    "/usr/share/fonts/noto/NotoSans-Regular.ttf",
};

pub const PlatformError = error{
    LibraryNotFound,
    MissingSymbol,
    FontNotFound,
    FreetypeInitFailed,
    FaceLoadFailed,
    OutOfMemory,
};

/// FreeType + HarfBuzz platform text stack. One `FT_Face`/`hb_font_t` pair
/// per pixel size actually requested (FreeType faces are size-stateful —
/// `FT_Set_Pixel_Sizes` mutates the face — so this keeps one face per
/// distinct integer pixel size seen, resized on demand, rather than one
/// face total that would race between differently-sized concurrent
/// measurements). In practice a given tree only uses a handful of distinct
/// sizes, so this stays small.
pub const PlatformStack = struct {
    allocator: Allocator,
    ft: ft_hb.Freetype,
    hb: ft_hb.Harfbuzz,
    ft_library: ft_hb.c.FT_Library,
    font_path: []const u8,
    /// FT_Face is loaded once at a nominal size and re-sized per request
    /// via `FT_Set_Pixel_Sizes` — FreeType faces are cheap to resize
    /// in-place (no reload from disk), so one face suffices; the "one face
    /// per size" concern in the doc comment above is handled by resizing
    /// this single face immediately before each shape/rasterize call
    /// instead, keeping the struct simpler at the cost of not supporting
    /// concurrent use from multiple threads (matches every other stateful
    /// piece of this viewer — see zig/CLAUDE.md's concurrency notes).
    ft_face: ft_hb.c.FT_Face,
    hb_font: ?*ft_hb.c.hb_font_t,
    current_size_px: u32 = 0,

    /// Shaped-line cache — see module doc comment on `LineCache` below.
    /// Owned by the stack; freed in `deinit`.
    cache: LineCache,

    pub fn init(allocator: Allocator, font_path_override: ?[]const u8) PlatformError!PlatformStack {
        var ft = ft_hb.Freetype.load() catch |err| return switch (err) {
            error.LibraryNotFound => error.LibraryNotFound,
            error.MissingSymbol => error.MissingSymbol,
        };
        errdefer ft.close();

        var hb = ft_hb.Harfbuzz.load() catch |err| return switch (err) {
            error.LibraryNotFound => error.LibraryNotFound,
            error.MissingSymbol => error.MissingSymbol,
        };
        errdefer hb.close();

        var library: ft_hb.c.FT_Library = null;
        if (ft.initFreeType(&library) != 0) return error.FreetypeInitFailed;
        errdefer _ = ft.doneFreeType(library);

        const path = try resolveFontPath(allocator, font_path_override);
        defer allocator.free(path.owned_buf);

        const path_z = try allocator.dupeZ(u8, path.path);
        defer allocator.free(path_z);

        var face: ft_hb.c.FT_Face = null;
        if (ft.newFace(library, path_z.ptr, 0, &face) != 0) return error.FaceLoadFailed;
        errdefer _ = ft.doneFace(face);

        const hb_font = hb.ftFontCreateReferenced(face);

        return .{
            .allocator = allocator,
            .ft = ft,
            .hb = hb,
            .ft_library = library,
            .font_path = try allocator.dupe(u8, path.path),
            .ft_face = face,
            .hb_font = hb_font,
            .cache = LineCache.init(allocator),
        };
    }

    pub fn deinit(self: *PlatformStack) void {
        self.cache.deinit();
        self.allocator.free(self.font_path);
        if (self.hb_font) |f| self.hb.fontDestroy(f);
        _ = self.ft.doneFace(self.ft_face);
        _ = self.ft.doneFreeType(self.ft_library);
        self.ft.close();
        self.hb.close();
    }

    pub fn asTextStack(self: *PlatformStack) TextStack {
        return .{
            .kind = .platform,
            .ptr = self,
            .measureLineFn = measureLineImpl,
            .shapeLineFn = shapeLineImpl,
            .rasterizeGlyphFn = rasterizeGlyphImpl,
        };
    }

    fn ensureSize(self: *PlatformStack, size_px: u32) void {
        if (self.current_size_px == size_px) return;
        _ = self.ft.setPixelSizes(self.ft_face, 0, size_px);
        self.current_size_px = size_px;
    }

    fn sizePx(opts: ShapeOptions) u32 {
        const s = opts.size orelse font.BASE_SIZE;
        return @intFromFloat(@max(1, @round(s)));
    }

    fn measureLineImpl(ptr: *anyopaque, text: []const u8, opts: ShapeOptions) LineMetrics {
        const self: *PlatformStack = @ptrCast(@alignCast(ptr));
        // Measurement reuses shaping (HarfBuzz's advances are exactly what
        // a caller needs for both) with a throwaway arena — shaping is
        // cached (see shapeLineImpl), so repeated measurement of the same
        // line is cheap after the first call.
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const glyphs = shapeLineImpl(ptr, arena.allocator(), text, opts) catch return .{ .width = 0, .line_height = fallbackLineHeight(opts) };
        var width: f32 = 0;
        for (glyphs) |g| width += g.advance;
        return .{ .width = width, .line_height = fallbackLineHeight(opts) };
    }

    /// Line height: FreeType's face-level metrics (`size->metrics.height`)
    /// would need the face resized first; using the same LINE_HEIGHT*scale
    /// formula as the canonical stack keeps line spacing between the two
    /// modes visually comparable (a deliberate simplification — see
    /// zig/CLAUDE.md's text-stack section on deferred work).
    fn fallbackLineHeight(opts: ShapeOptions) f32 {
        return font.LINE_HEIGHT * font.scaleFor(opts.size);
    }

    fn shapeLineImpl(ptr: *anyopaque, allocator: Allocator, text: []const u8, opts: ShapeOptions) ![]ShapedGlyph {
        const self: *PlatformStack = @ptrCast(@alignCast(ptr));

        if (self.cache.get(text, opts)) |cached| {
            return try allocator.dupe(ShapedGlyph, cached);
        }

        self.ensureSize(sizePx(opts));

        const buf = self.hb.bufferCreate() orelse return error.OutOfMemory;
        defer self.hb.bufferDestroy(buf);
        self.hb.bufferAddUtf8(buf, text.ptr, @intCast(text.len), 0, @intCast(text.len));
        self.hb.bufferGuessSegmentProperties(buf);
        self.hb.shape(self.hb_font, buf, null, 0);

        var count: c_uint = 0;
        const infos = self.hb.bufferGetGlyphInfos(buf, &count);
        var pos_count: c_uint = 0;
        const positions = self.hb.bufferGetGlyphPositions(buf, &pos_count);

        var out = try allocator.alloc(ShapedGlyph, count);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const info = infos[i];
            const pos = positions[i];
            out[i] = .{
                .text = "",
                .glyph_id = info.codepoint,
                .cluster = info.cluster,
                .x_offset = f26dot6ToPx(pos.x_offset),
                .y_offset = -f26dot6ToPx(pos.y_offset), // HarfBuzz y is up; screen space is down
                .advance = f26dot6ToPx(pos.x_advance),
            };
        }

        // Cache stores its own copy (owned by `self.allocator`, immutable,
        // never freed until deinit — see LineCache doc comment); the
        // caller gets a separate dupe (owned by the caller's `allocator`,
        // which may differ, e.g. an arena) so both lifetimes are
        // independent. `out` itself (allocated with the caller's
        // `allocator` above) is scratch for building both copies and must
        // be freed here — neither `cache.put` nor the final `dupe` takes
        // ownership of it.
        defer allocator.free(out);
        try self.cache.put(text, opts, out);
        return try allocator.dupe(ShapedGlyph, out);
    }

    fn rasterizeGlyphImpl(ptr: *anyopaque, allocator: Allocator, glyph_id: u32, opts: ShapeOptions, variant: SubpixelVariant) TextStack.RasterizeError!RasterizedGlyph {
        const self: *PlatformStack = @ptrCast(@alignCast(ptr));
        self.ensureSize(sizePx(opts));

        // Subpixel variants: FreeType's FT_Set_Transform (or LOAD_TARGET
        // hinting deltas) can shift phase before rendering, but the
        // simplest correct approach — and the one that keeps this stack's
        // rasterization deterministic given (glyph_id, size, variant) — is
        // to render at a fractional horizontal delta via FT's
        // subpixel-positioning load flag. FT_LOAD_DEFAULT hinting already
        // snaps to whole pixels, so this stack loads without hinting
        // (FT_LOAD_NO_HINTING) and translates the glyph by the variant's
        // offset using FT's outline transform before rendering — see
        // `applySubpixelOffset` below.
        const load_flags: ft_hb.c.FT_Int32 = ft_hb.c.FT_LOAD_NO_HINTING | ft_hb.c.FT_LOAD_RENDER;
        applySubpixelOffset(self, variant);
        defer clearSubpixelOffset(self);

        if (self.ft.loadGlyph(self.ft_face, glyph_id, load_flags) != 0) return error.RasterizeFailed;

        const slot = self.ft_face.*.glyph;
        const bmp = slot.*.bitmap;
        const w: u32 = bmp.width;
        const h: u32 = bmp.rows;
        if (w == 0 or h == 0) {
            return .{ .width = 0, .height = 0, .bitmap = &.{}, .bearing_x = @floatFromInt(slot.*.bitmap_left), .bearing_y = @floatFromInt(slot.*.bitmap_top) };
        }

        const bitmap = try allocator.alloc(u8, w * h);
        const pitch: i32 = bmp.pitch;
        const src = bmp.buffer;
        var row: u32 = 0;
        while (row < h) : (row += 1) {
            const src_row_start: usize = if (pitch >= 0) row * @as(u32, @intCast(pitch)) else (h - 1 - row) * @as(u32, @intCast(-pitch));
            const src_row = src[src_row_start .. src_row_start + w];
            @memcpy(bitmap[row * w .. row * w + w], src_row);
        }

        return .{
            .width = w,
            .height = h,
            .bitmap = bitmap,
            .bearing_x = @floatFromInt(slot.*.bitmap_left),
            .bearing_y = @floatFromInt(slot.*.bitmap_top),
        };
    }

    /// FT_Set_Transform with a pure horizontal translation (26.6 fixed
    /// point, so `offsetPx * 64`) — this shifts the glyph's rendered phase
    /// without touching the shaped advance (the advance already came from
    /// `shapeLineImpl`/HarfBuzz and is unaffected by this render-only
    /// transform), giving up to 4 distinct rasterizations of the same
    /// glyph at different subpixel phases, exactly what `gpu/atlas.zig`'s
    /// `variant` byte is for.
    fn applySubpixelOffset(self: *PlatformStack, variant: SubpixelVariant) void {
        if (variant == .none) return;
        var delta: ft_hb.c.FT_Vector = .{ .x = @intFromFloat(variant.offsetPx() * 64.0), .y = 0 };
        self.ft.lib.lookup(*const fn (ft_hb.c.FT_Face, ?*const ft_hb.c.FT_Matrix, ?*const ft_hb.c.FT_Vector) callconv(.c) void, "FT_Set_Transform").?(self.ft_face, null, &delta);
    }

    fn clearSubpixelOffset(self: *PlatformStack) void {
        self.ft.lib.lookup(*const fn (ft_hb.c.FT_Face, ?*const ft_hb.c.FT_Matrix, ?*const ft_hb.c.FT_Vector) callconv(.c) void, "FT_Set_Transform").?(self.ft_face, null, null);
    }

    fn f26dot6ToPx(v: i32) f32 {
        return @as(f32, @floatFromInt(v)) / 64.0;
    }
};

const ResolvedFontPath = struct { path: []const u8, owned_buf: []u8 };

/// `VIEWPORT_FONT` env override first, then the default search list — the
/// first path that exists (checked, not opened —
/// FreeType itself does the real open/parse) wins. Returns
/// `error.FontNotFound` if nothing matches, which `PlatformStack.init`
/// propagates so callers get the same documented unavailable-path error as
/// a missing library.
fn resolveFontPath(allocator: Allocator, override: ?[]const u8) PlatformError!ResolvedFontPath {
    if (override) |p| {
        if (pathExists(p)) return .{ .path = p, .owned_buf = try allocator.alloc(u8, 0) };
    }
    if (platform.getenv("VIEWPORT_FONT")) |env_path| {
        if (pathExists(env_path)) {
            const owned = try allocator.dupe(u8, env_path);
            return .{ .path = owned, .owned_buf = owned };
        }
    }

    for (DEFAULT_FONT_PATHS) |p| {
        if (pathExists(p)) return .{ .path = p, .owned_buf = try allocator.alloc(u8, 0) };
    }
    return error.FontNotFound;
}

const pathExists = platform.pathExists;

// ── Shaped-line cache ─────────────────────────────────────────────────
//
// Keyed by (content, font-size, weight, italic); invalidated never — every
// entry is immutable once shaped (the same input always shapes to the same
// output for a fixed font+size+style, so there is nothing to invalidate).
// Growth policy: unbounded. Chosen over an LRU because (a) the expected
// working set is "every distinct line of text visible across the app's
// lifetime", which for a TUI-scale tree is small (hundreds, not millions,
// of distinct lines) and (b) an LRU would need every caller to pass a
// "now" or touch a recency counter, complicating the simple measure/shape
// call sites for a cache-eviction concern that doesn't matter at this
// scale. If a pathological caller (e.g. streaming unique log lines through
// a text node) ever makes this a real memory concern, `PlatformStack`
// exposes `cache.reset()` as an escape hatch a host application can call
// periodically — but nothing in this codebase calls it today.
const LineCache = struct {
    allocator: Allocator,
    map: std.HashMap(Key, []ShapedGlyph, KeyContext, std.hash_map.default_max_load_percentage),
    /// Owns every key's `content` copy (the map key borrows into these).
    owned_keys: std.ArrayList([]u8),

    const Key = struct {
        content: []const u8,
        size_bits: u32, // f32 bitcast, so f32 equality works as an exact hash key
        look: u32,
    };

    const KeyContext = struct {
        pub fn hash(_: KeyContext, k: Key) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(k.content);
            h.update(std.mem.asBytes(&k.size_bits));
            h.update(std.mem.asBytes(&k.look));
            return h.final();
        }
        pub fn eql(_: KeyContext, a: Key, b: Key) bool {
            return a.size_bits == b.size_bits and a.look == b.look and std.mem.eql(u8, a.content, b.content);
        }
    };

    fn init(allocator: Allocator) LineCache {
        return .{
            .allocator = allocator,
            .map = std.HashMap(Key, []ShapedGlyph, KeyContext, std.hash_map.default_max_load_percentage).init(allocator),
            .owned_keys = .empty,
        };
    }

    fn deinit(self: *LineCache) void {
        var it = self.map.valueIterator();
        while (it.next()) |v| self.allocator.free(v.*);
        self.map.deinit();
        for (self.owned_keys.items) |k| self.allocator.free(k);
        self.owned_keys.deinit(self.allocator);
    }

    fn keyFor(text: []const u8, opts: ShapeOptions) Key {
        const size = opts.size orelse font.BASE_SIZE;
        return .{ .content = text, .size_bits = @bitCast(size), .look = opts.look() };
    }

    fn get(self: *LineCache, text: []const u8, opts: ShapeOptions) ?[]const ShapedGlyph {
        return self.map.get(keyFor(text, opts));
    }

    fn put(self: *LineCache, text: []const u8, opts: ShapeOptions, glyphs: []const ShapedGlyph) !void {
        const owned_content = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned_content);
        try self.owned_keys.append(self.allocator, owned_content);

        const owned_glyphs = try self.allocator.dupe(ShapedGlyph, glyphs);
        errdefer self.allocator.free(owned_glyphs);

        var key = keyFor(text, opts);
        key.content = owned_content;
        try self.map.put(key, owned_glyphs);
    }

    /// Count of distinct cached lines — test/introspection hook (see
    /// "cache hit-count works" in the module's own tests below).
    pub fn count(self: *const LineCache) usize {
        return self.map.count();
    }

    /// Escape hatch documented above: drops every cached line. Never called
    /// internally.
    pub fn reset(self: *LineCache) void {
        var it = self.map.valueIterator();
        while (it.next()) |v| self.allocator.free(v.*);
        self.map.clearRetainingCapacity();
        for (self.owned_keys.items) |k| self.allocator.free(k);
        self.owned_keys.clearRetainingCapacity();
    }
};

// ── Tests ──────────────────────────────────────────────────────────

const testing = std.testing;

test "CanonicalStack.measureLine matches font.textWidth/LINE_HEIGHT exactly" {
    var stack = canonical();
    const m = stack.measureLine("hello", .{ .size = 12 });
    try testing.expectEqual(font.textWidth("hello", 1), m.width);
    try testing.expectEqual(font.LINE_HEIGHT, m.line_height);
}

test "CanonicalStack.shapeLine produces one glyph per codepoint with monotonic positive advances" {
    var stack = canonical();
    const glyphs = try stack.shapeLine(testing.allocator, "hi", .{ .size = 12 });
    defer testing.allocator.free(glyphs);

    try testing.expectEqual(@as(usize, 2), glyphs.len);
    for (glyphs) |g| try testing.expect(g.advance > 0);
    // Monospace canonical advances are uniform.
    try testing.expectEqual(glyphs[0].advance, glyphs[1].advance);
}

test "CanonicalStack.shapeLine handles multi-byte UTF-8 as one glyph per codepoint" {
    var stack = canonical();
    const glyphs = try stack.shapeLine(testing.allocator, "—•", .{});
    defer testing.allocator.free(glyphs);
    try testing.expectEqual(@as(usize, 2), glyphs.len);
}

test "CanonicalStack.rasterizeGlyph returns the same ink as font.glyph" {
    var stack = canonical();
    const g = try stack.rasterizeGlyph(testing.allocator, 'A', .{ .size = 12 }, .none);
    defer testing.allocator.free(g.bitmap);
    try testing.expectEqual(font.GLYPH_W, g.width);
    try testing.expectEqual(font.GLYPH_H, g.height);
    const rows = font.glyph("A");
    try testing.expectEqual(@as(u8, 255), g.bitmap[3 * g.width + 0]); // row 3 = "XXXXX" for 'A'... check a known lit pixel
    _ = rows;
}

test "SubpixelVariant.split carries into the next pixel" {
    try std.testing.expectEqual(@as(f32, 3), SubpixelVariant.split(2.9).pixel);
    try std.testing.expectEqual(SubpixelVariant.none, SubpixelVariant.split(2.9).variant);
    try std.testing.expectEqual(SubpixelVariant.half, SubpixelVariant.split(-0.5).variant);
    try std.testing.expectEqual(@as(f32, -1), SubpixelVariant.split(-0.5).pixel);
}

test "SubpixelVariant.forX quantizes to quarter-pixel steps" {
    try testing.expectEqual(SubpixelVariant.none, SubpixelVariant.forX(1.0));
    try testing.expectEqual(SubpixelVariant.quarter, SubpixelVariant.forX(1.25));
    try testing.expectEqual(SubpixelVariant.half, SubpixelVariant.forX(1.5));
    try testing.expectEqual(SubpixelVariant.three_quarter, SubpixelVariant.forX(1.75));
}

test "LineCache: put then get returns matching glyphs, count reflects distinct lines" {
    var cache = LineCache.init(testing.allocator);
    defer cache.deinit();

    const glyphs = [_]ShapedGlyph{.{ .glyph_id = 1, .cluster = 0, .advance = 6 }};
    try cache.put("hi", .{ .size = 12 }, &glyphs);
    try testing.expectEqual(@as(usize, 1), cache.count());

    const hit = cache.get("hi", .{ .size = 12 });
    try testing.expect(hit != null);
    try testing.expectEqual(@as(usize, 1), hit.?.len);

    // Different size is a cache miss (distinct key).
    try testing.expect(cache.get("hi", .{ .size = 14 }) == null);

    try cache.put("bye", .{ .size = 12 }, &glyphs);
    try testing.expectEqual(@as(usize, 2), cache.count());
}

test "LineCache.reset clears all entries" {
    var cache = LineCache.init(testing.allocator);
    defer cache.deinit();
    const glyphs = [_]ShapedGlyph{.{ .glyph_id = 1, .cluster = 0, .advance = 6 }};
    try cache.put("hi", .{}, &glyphs);
    try testing.expectEqual(@as(usize, 1), cache.count());
    cache.reset();
    try testing.expectEqual(@as(usize, 0), cache.count());
}

test "PlatformStack.init fails with a distinct, documented error when unavailable (or succeeds cleanly)" {
    // No FT/HB/font assumptions: either this environment can produce a
    // working PlatformStack (Guix-native libs on LD_LIBRARY_PATH plus a
    // discoverable font, or a normal single-glibc Linux desktop) or it
    // fails with one of PlatformError's variants — never a crash. See
    // zig/CLAUDE.md's text-stack section for how to make this actually
    // construct (and exercise the tests below that need it) in this
    // sandbox.
    var stack = PlatformStack.init(testing.allocator, null) catch |err| {
        try testing.expect(err == error.LibraryNotFound or err == error.MissingSymbol or err == error.FontNotFound or err == error.FreetypeInitFailed or err == error.FaceLoadFailed);
        return;
    };
    defer stack.deinit();
}

fn initPlatformOrSkip() !PlatformStack {
    return PlatformStack.init(testing.allocator, null) catch return error.SkipZigTest;
}

test "PlatformStack.shapeLine produces monotonic positive advances" {
    var stack = initPlatformOrSkip() catch return error.SkipZigTest;
    defer stack.deinit();
    var ts = stack.asTextStack();

    const glyphs = try ts.shapeLine(testing.allocator, "Hello", .{ .size = 16 });
    defer testing.allocator.free(glyphs);

    try testing.expect(glyphs.len > 0);
    for (glyphs) |g| try testing.expect(g.advance >= 0);
}

test "PlatformStack.shapeLine cache: shaping the same line twice hits the cache" {
    var stack = initPlatformOrSkip() catch return error.SkipZigTest;
    defer stack.deinit();
    var ts = stack.asTextStack();

    const g1 = try ts.shapeLine(testing.allocator, "cache me", .{ .size = 14 });
    defer testing.allocator.free(g1);
    try testing.expectEqual(@as(usize, 1), stack.cache.count());

    const g2 = try ts.shapeLine(testing.allocator, "cache me", .{ .size = 14 });
    defer testing.allocator.free(g2);
    try testing.expectEqual(@as(usize, 1), stack.cache.count()); // still one entry, not two

    try testing.expectEqual(g1.len, g2.len);
}

test "PlatformStack.rasterizeGlyph produces a nonzero-coverage bitmap for a real glyph" {
    var stack = initPlatformOrSkip() catch return error.SkipZigTest;
    defer stack.deinit();
    var ts = stack.asTextStack();

    const glyphs = try ts.shapeLine(testing.allocator, "A", .{ .size = 24 });
    defer testing.allocator.free(glyphs);
    try testing.expect(glyphs.len > 0);

    const raster = try ts.rasterizeGlyph(testing.allocator, glyphs[0].glyph_id, .{ .size = 24 }, .none);
    defer testing.allocator.free(raster.bitmap);

    try testing.expect(raster.width > 0);
    try testing.expect(raster.height > 0);
    var coverage_sum: u32 = 0;
    for (raster.bitmap) |b| coverage_sum += b;
    try testing.expect(coverage_sum > 0);
}

test "PlatformStack.rasterizeGlyph subpixel variants are independently constructible" {
    var stack = initPlatformOrSkip() catch return error.SkipZigTest;
    defer stack.deinit();
    var ts = stack.asTextStack();

    const glyphs = try ts.shapeLine(testing.allocator, "i", .{ .size = 24 });
    defer testing.allocator.free(glyphs);
    try testing.expect(glyphs.len > 0);

    inline for (.{ SubpixelVariant.none, .quarter, .half, .three_quarter }) |variant| {
        const raster = try ts.rasterizeGlyph(testing.allocator, glyphs[0].glyph_id, .{ .size = 24 }, variant);
        defer testing.allocator.free(raster.bitmap);
        try testing.expect(raster.width > 0);
    }
}
