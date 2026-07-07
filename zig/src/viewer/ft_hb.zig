// ft_hb.zig — runtime (dlopen) bindings to the system's FreeType + HarfBuzz
// shared libraries, for the optional platform text-shaping/rasterization
// path (`text_stack.PlatformStack`). See
// `specs/design-decisions.md` → "Text metrics & shaping: hybrid
// canonical/platform" for the contract this implements: canonical (the
// embedded bitmap font, `font.zig`) stays the default and the conformance
// basis; this module is only ever touched when a viewer explicitly opts
// into `.platform` text metrics.
//
// Same two deliberate choices as `gpu/wgpu_native.zig` (see that file's
// doc comment for the full rationale), applied to two libraries instead
// of one:
//
//  1. Types come from `@cImport`-ing the real system headers (FreeType's
//     `FT_Face`/`FT_GlyphSlot`/`FT_Bitmap`, HarfBuzz's `hb_buffer_t`/
//     `hb_glyph_info_t`/`hb_glyph_position_t`) — correct struct layouts for
//     free, and `hb-ft.h` gives `hb_ft_font_create_referenced`, which turns
//     "wire an hb_font_t up to an FT_Face" into one call instead of a
//     hand-rolled hb_font_funcs_t callback table.
//  2. Function *pointers* are resolved at runtime via `std.DynLib`, not
//     linked at build time — `zig build`/`zig build test` never depend on
//     libfreetype.so.6/libharfbuzz.so.0 existing. Only actually
//     constructing a `PlatformStack` does, and it fails the same
//     documented way GPU init does: a distinct error
//     (`error.PlatformUnavailable`), never a build failure or a crash.
//
// System headers aren't vendored (unlike wgpu-native's, which shipped no
// system package) — see zig/CLAUDE.md's text-stack section for how build.zig
// locates FreeType/HarfBuzz include paths (pkg-config-style env override,
// falling back to common system locations) and why that's safe even when
// neither library is installed (the include path is only used to resolve
// `@cImport`'s C types at comptime; a missing header there is a build-time
// concern, distinct from the dlopen availability check this module makes
// at runtime — see the "opt-in" contract above: most builds have the
// headers as of a decent Freetype2/HarfBuzz dev-package install, but a
// system with neither installed at all cannot compile this file, matching
// the constraint that platform shaping needs *something* present to even
// attempt).

const std = @import("std");

pub const c = @cImport({
    @cInclude("ft2build.h");
    @cInclude("freetype/freetype.h");
    @cInclude("hb.h");
    @cInclude("hb-ft.h");
});

/// System-conventional sonames, resolved via `std.DynLib.open` (which
/// consults the normal runtime linker search path — LD_LIBRARY_PATH,
/// ld.so.cache, DT_RUNPATH, …). No absolute path is hardcoded, unlike
/// wgpu-native's vendored `.so` (there is no vendored copy here — see
/// module doc comment).
pub const FREETYPE_SONAME = "libfreetype.so.6";
pub const HARFBUZZ_SONAME = "libharfbuzz.so.0";

/// FreeType entry points the platform text stack needs: library init/
/// shutdown, face load/free, size selection, per-glyph load+render, and
/// char-to-glyph-index lookup (used as a coverage probe — see
/// `text_stack.zig`'s fallback-glyph handling).
pub const Freetype = struct {
    lib: std.DynLib,

    initFreeType: *const fn (*c.FT_Library) callconv(.c) c.FT_Error,
    doneFreeType: *const fn (c.FT_Library) callconv(.c) c.FT_Error,
    newFace: *const fn (c.FT_Library, [*c]const u8, c.FT_Long, *c.FT_Face) callconv(.c) c.FT_Error,
    doneFace: *const fn (c.FT_Face) callconv(.c) c.FT_Error,
    setPixelSizes: *const fn (c.FT_Face, c.FT_UInt, c.FT_UInt) callconv(.c) c.FT_Error,
    getCharIndex: *const fn (c.FT_Face, c.FT_ULong) callconv(.c) c.FT_UInt,
    loadGlyph: *const fn (c.FT_Face, c.FT_UInt, c.FT_Int32) callconv(.c) c.FT_Error,
    renderGlyph: *const fn (c.FT_GlyphSlot, c.FT_Render_Mode) callconv(.c) c.FT_Error,

    /// FT symbol names don't follow one mechanical case rule (unlike wgpu's
    /// uniform `wgpu` + PascalCase field name), so this is an explicit table
    /// (field name -> C symbol) rather than `wgpu_native.zig`'s comptime
    /// name-derivation.
    const symbol_names = .{
        .{ "initFreeType", "FT_Init_FreeType" },
        .{ "doneFreeType", "FT_Done_FreeType" },
        .{ "newFace", "FT_New_Face" },
        .{ "doneFace", "FT_Done_Face" },
        .{ "setPixelSizes", "FT_Set_Pixel_Sizes" },
        .{ "getCharIndex", "FT_Get_Char_Index" },
        .{ "loadGlyph", "FT_Load_Glyph" },
        .{ "renderGlyph", "FT_Render_Glyph" },
    };

    pub fn load() !Freetype {
        var lib = std.DynLib.open(FREETYPE_SONAME) catch return error.LibraryNotFound;
        errdefer lib.close();
        var self: Freetype = undefined;
        self.lib = lib;
        inline for (symbol_names) |entry| {
            const field_name, const sym = entry;
            @field(self, field_name) = self.lib.lookup(@TypeOf(@field(self, field_name)), sym) orelse return error.MissingSymbol;
        }
        return self;
    }

    pub fn close(self: *Freetype) void {
        self.lib.close();
    }
};

/// HarfBuzz entry points: buffer lifecycle + UTF-8 fill, segment property
/// guessing (script/direction/language autodetect — the "just shape this
/// plain string" path, no app-level BiDi/itemization yet), `hb_shape`
/// itself, glyph info/position readback, an `hb_font_t` bound straight to
/// an `FT_Face` (`hb-ft.h`'s `hb_ft_font_create_referenced`), and
/// teardown.
pub const Harfbuzz = struct {
    lib: std.DynLib,

    bufferCreate: *const fn () callconv(.c) ?*c.hb_buffer_t,
    bufferDestroy: *const fn (?*c.hb_buffer_t) callconv(.c) void,
    bufferAddUtf8: *const fn (?*c.hb_buffer_t, [*c]const u8, c_int, c_uint, c_int) callconv(.c) void,
    bufferGuessSegmentProperties: *const fn (?*c.hb_buffer_t) callconv(.c) void,
    bufferGetGlyphInfos: *const fn (?*c.hb_buffer_t, ?*c_uint) callconv(.c) [*c]c.hb_glyph_info_t,
    bufferGetGlyphPositions: *const fn (?*c.hb_buffer_t, ?*c_uint) callconv(.c) [*c]c.hb_glyph_position_t,
    shape: *const fn (?*c.hb_font_t, ?*c.hb_buffer_t, [*c]const c.hb_feature_t, c_uint) callconv(.c) void,
    ftFontCreateReferenced: *const fn (c.FT_Face) callconv(.c) ?*c.hb_font_t,
    fontDestroy: *const fn (?*c.hb_font_t) callconv(.c) void,

    const symbol_names = .{
        .{ "bufferCreate", "hb_buffer_create" },
        .{ "bufferDestroy", "hb_buffer_destroy" },
        .{ "bufferAddUtf8", "hb_buffer_add_utf8" },
        .{ "bufferGuessSegmentProperties", "hb_buffer_guess_segment_properties" },
        .{ "bufferGetGlyphInfos", "hb_buffer_get_glyph_infos" },
        .{ "bufferGetGlyphPositions", "hb_buffer_get_glyph_positions" },
        .{ "shape", "hb_shape" },
        .{ "ftFontCreateReferenced", "hb_ft_font_create_referenced" },
        .{ "fontDestroy", "hb_font_destroy" },
    };

    pub fn load() !Harfbuzz {
        var lib = std.DynLib.open(HARFBUZZ_SONAME) catch return error.LibraryNotFound;
        errdefer lib.close();
        var self: Harfbuzz = undefined;
        self.lib = lib;
        inline for (symbol_names) |entry| {
            const field_name, const sym = entry;
            @field(self, field_name) = self.lib.lookup(@TypeOf(@field(self, field_name)), sym) orelse return error.MissingSymbol;
        }
        return self;
    }

    pub fn close(self: *Harfbuzz) void {
        self.lib.close();
    }
};

// ── Tests ──────────────────────────────────────────────────────────

const testing = std.testing;

test "Freetype.load fails cleanly (LibraryNotFound or ok) without crashing" {
    // Runs everywhere: this environment may or may not have libfreetype
    // installed at the conventional soname. Either outcome is a pass —
    // this only asserts the failure mode is the documented error, not a
    // segfault or hang.
    var ft = Freetype.load() catch |err| {
        try testing.expect(err == error.LibraryNotFound or err == error.MissingSymbol);
        return;
    };
    ft.close();
}

test "Harfbuzz.load fails cleanly (LibraryNotFound or ok) without crashing" {
    var hb = Harfbuzz.load() catch |err| {
        try testing.expect(err == error.LibraryNotFound or err == error.MissingSymbol);
        return;
    };
    hb.close();
}
