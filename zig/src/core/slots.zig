// slots.zig — Standard slot-space layout and vocabularies.
//
// Mirrors ../../../src/core/slots.ts. The slot table is a single flat
// numeric namespace with reserved ranges:
//
//   0–63     standard theme tokens (viewer-populated; apps reference, never DEFINE)
//   64–127   standard non-color tokens (type scale, radius, elevation — reserved)
//   128–191  viewer-owned input cells (viewer-written; apps SUBSCRIBE)
//   192–255  viewer-owned preference cells (app-elicited via SUBSCRIBE)
//   256+     app slots (app-defined; user may override any slot atomically)

const std = @import("std");

// ── Ranges ──────────────────────────────────────────────────────────

pub const THEME_TOKEN_MIN: u32 = 0;
pub const THEME_TOKEN_MAX: u32 = 63;
pub const STANDARD_EXTRA_MIN: u32 = 64;
pub const STANDARD_EXTRA_MAX: u32 = 127;
pub const INPUT_CELL_MIN: u32 = 128;
pub const INPUT_CELL_MAX: u32 = 191;
pub const PREFERENCE_CELL_MIN: u32 = 192;
pub const PREFERENCE_CELL_MAX: u32 = 255;
pub const APP_SLOT_MIN: u32 = 256;

/// May the app DEFINE this slot?
pub fn isAppDefinable(slot: u32) bool {
    return slot >= APP_SLOT_MIN;
}

/// May the viewer write this slot (input/preference cells + theme population)?
pub fn isViewerOwned(slot: u32) bool {
    return slot < APP_SLOT_MIN;
}

/// Is this a viewer-owned cell an app may SUBSCRIBE to?
pub fn isSubscribable(slot: u32) bool {
    return slot >= INPUT_CELL_MIN and slot <= PREFERENCE_CELL_MAX;
}

// ── Standard theme tokens (Tier 1 + status quartet + derived) ──────

pub const TokenSlot = enum(u32) {
    surface = 0,
    surface_raised = 1,
    text_primary = 2,
    text_secondary = 3,
    border = 4,
    accent = 5,
    error_token = 6,
    warning = 7,
    success = 8,
    info = 9,
    /// Standard derived cell: contrast-text against ACCENT.
    text_on_accent = 10,
    /// Standard derived cell: focus indicator color, derived from ACCENT.
    focus_ring = 11,
};

pub fn tokenName(slot: u32) ?[]const u8 {
    return switch (slot) {
        @intFromEnum(TokenSlot.surface) => "surface",
        @intFromEnum(TokenSlot.surface_raised) => "surface-raised",
        @intFromEnum(TokenSlot.text_primary) => "text-primary",
        @intFromEnum(TokenSlot.text_secondary) => "text-secondary",
        @intFromEnum(TokenSlot.border) => "border",
        @intFromEnum(TokenSlot.accent) => "accent",
        @intFromEnum(TokenSlot.error_token) => "error",
        @intFromEnum(TokenSlot.warning) => "warning",
        @intFromEnum(TokenSlot.success) => "success",
        @intFromEnum(TokenSlot.info) => "info",
        @intFromEnum(TokenSlot.text_on_accent) => "text-on-accent",
        @intFromEnum(TokenSlot.focus_ring) => "focus-ring",
        else => null,
    };
}

// ── Standard state vocabulary ───────────────────────────────────────

/// States the viewer sets from its input model.
pub const VIEWER_STATES = [_][]const u8{
    "hover",
    "focus",
    "focus-visible",
    "pressed",
    "window-active",
    "dragged",
};

/// Standard app-set (domain-semantic) states.
pub const APP_STATES = [_][]const u8{
    "disabled",
    "selected",
    "current",
    "checked",
    "expanded",
    "invalid",
    "toggled",
    "indeterminate",
    "required",
    "busy",
    "read-only",
};

/// `disabled` is a suppressor, not a peer: it short-circuits these states
/// unconditionally, regardless of compound-value key order.
pub const SUPPRESSED_BY_DISABLED = [_][]const u8{
    "hover",
    "pressed",
    "focus-visible",
};

pub fn isSuppressedByDisabled(state: []const u8) bool {
    for (SUPPRESSED_BY_DISABLED) |s| {
        if (std.mem.eql(u8, s, state)) return true;
    }
    return false;
}

/// The compound-value fallback key.
pub const STATE_DEFAULT = "default";

// ── Standard input cells (viewer-written; apps subscribe) ──────────

pub const InputCell = enum(u32) {
    /// Continuous: { target: number|null, seq } — the single focus owner.
    focused_node = 128,
    /// Continuous: { target: number|null, seq }.
    hover_target = 129,
    /// Continuous: { x, y, target, buttons, seq }.
    pointer_position = 130,
    /// Occurrence: { target, x, y, button, clickCount, seq }.
    click = 131,
    /// Occurrence: { key, phase: 'press'|'repeat'|'release', modifiers, target, seq }.
    key = 132,
    /// Occurrence: { target, text, source: 'keyboard'|'ime'|'paste'|'autocomplete', seq }.
    text_commit = 133,
    /// Continuous: { target, scrollTop, scrollLeft, seq }.
    scroll_position = 134,
    /// Continuous: modifier bitmask { modifiers, seq }.
    modifier_state = 135,
    /// Ambient: { modality: 'keyboard'|'pointer'|'touch', seq }.
    input_modality = 136,
};

pub fn inputCellName(slot: u32) ?[]const u8 {
    return switch (slot) {
        @intFromEnum(InputCell.focused_node) => "focused-node",
        @intFromEnum(InputCell.hover_target) => "hover-target",
        @intFromEnum(InputCell.pointer_position) => "pointer-position",
        @intFromEnum(InputCell.click) => "click",
        @intFromEnum(InputCell.key) => "key",
        @intFromEnum(InputCell.text_commit) => "text-commit",
        @intFromEnum(InputCell.scroll_position) => "scroll-position",
        @intFromEnum(InputCell.modifier_state) => "modifier-state",
        @intFromEnum(InputCell.input_modality) => "input-modality",
        else => null,
    };
}

/// Occurrence cells are never coalesced; continuous cells may be rate-limited.
pub fn isOccurrenceCell(slot: u32) bool {
    return slot == @intFromEnum(InputCell.click) or
        slot == @intFromEnum(InputCell.key) or
        slot == @intFromEnum(InputCell.text_commit);
}

// ── Standard preference cells (app-elicited, never ambient) ────────

pub const PreferenceCell = enum(u32) {
    /// {value: 'no-preference'|'light'|'dark', seq}
    color_scheme = 192,
    /// {value: 'no-preference'|'reduce', seq}
    reduced_motion = 193,
    /// {value: 'no-preference'|'more'|'less', seq}
    contrast = 194,
    /// {value: 'none'|'active', seq}
    forced_colors = 195,
    /// {value: 'no-preference'|'reduce', seq}
    reduced_transparency = 196,
    /// {value: boolean, seq}
    bold_text = 197,
    /// {value: ordinal bucket -2..4 (0 = default), seq} — bucketed, never a raw float.
    text_scale = 198,
    /// {value: 'control'|'command', seq} — what "mod" is in shortcuts.
    main_modifier = 199,
    /// {value: the name of a time zone, such as 'Europe/Berlin', seq}
    time_zone = 200,
    /// {value: minutes ahead of UTC, now, seq}
    utc_offset = 201,
    /// {value: 12|24, seq}
    hour_cycle = 202,
    /// {value: how wide the viewer's letters are (protocol.md §6.4), or '', seq}
    letter_widths = 203,
};

pub fn preferenceCellName(slot: u32) ?[]const u8 {
    return switch (slot) {
        @intFromEnum(PreferenceCell.color_scheme) => "color-scheme",
        @intFromEnum(PreferenceCell.reduced_motion) => "reduced-motion",
        @intFromEnum(PreferenceCell.contrast) => "contrast",
        @intFromEnum(PreferenceCell.forced_colors) => "forced-colors",
        @intFromEnum(PreferenceCell.reduced_transparency) => "reduced-transparency",
        @intFromEnum(PreferenceCell.bold_text) => "bold-text",
        @intFromEnum(PreferenceCell.text_scale) => "text-scale",
        @intFromEnum(PreferenceCell.main_modifier) => "main-modifier",
        @intFromEnum(PreferenceCell.time_zone) => "time-zone",
        @intFromEnum(PreferenceCell.utc_offset) => "utc-offset",
        @intFromEnum(PreferenceCell.hour_cycle) => "hour-cycle",
        @intFromEnum(PreferenceCell.letter_widths) => "letter-widths",
        else => null,
    };
}

// ── Tests ──────────────────────────────────────────────────────────

test "range boundaries match the TS reference" {
    try std.testing.expectEqual(@as(u32, 0), THEME_TOKEN_MIN);
    try std.testing.expectEqual(@as(u32, 63), THEME_TOKEN_MAX);
    try std.testing.expectEqual(@as(u32, 128), INPUT_CELL_MIN);
    try std.testing.expectEqual(@as(u32, 191), INPUT_CELL_MAX);
    try std.testing.expectEqual(@as(u32, 192), PREFERENCE_CELL_MIN);
    try std.testing.expectEqual(@as(u32, 255), PREFERENCE_CELL_MAX);
    try std.testing.expectEqual(@as(u32, 256), APP_SLOT_MIN);
}

test "key input cell numbers" {
    try std.testing.expectEqual(@as(u32, 130), @intFromEnum(InputCell.pointer_position));
    try std.testing.expectEqual(@as(u32, 131), @intFromEnum(InputCell.click));
    try std.testing.expectEqual(@as(u32, 132), @intFromEnum(InputCell.key));
    try std.testing.expectEqual(@as(u32, 133), @intFromEnum(InputCell.text_commit));
    try std.testing.expectEqual(@as(u32, 134), @intFromEnum(InputCell.scroll_position));
}

test "occurrence cells" {
    try std.testing.expect(isOccurrenceCell(@intFromEnum(InputCell.click)));
    try std.testing.expect(isOccurrenceCell(@intFromEnum(InputCell.key)));
    try std.testing.expect(isOccurrenceCell(@intFromEnum(InputCell.text_commit)));
    try std.testing.expect(!isOccurrenceCell(@intFromEnum(InputCell.pointer_position)));
}

test "isAppDefinable / isViewerOwned / isSubscribable" {
    try std.testing.expect(!isAppDefinable(255));
    try std.testing.expect(isAppDefinable(256));
    try std.testing.expect(isViewerOwned(0));
    try std.testing.expect(!isViewerOwned(256));
    try std.testing.expect(!isSubscribable(5));
    try std.testing.expect(isSubscribable(131));
    try std.testing.expect(isSubscribable(198));
    try std.testing.expect(!isSubscribable(256));
}

test "disabled suppresses hover/pressed/focus-visible" {
    try std.testing.expect(isSuppressedByDisabled("hover"));
    try std.testing.expect(isSuppressedByDisabled("pressed"));
    try std.testing.expect(isSuppressedByDisabled("focus-visible"));
    try std.testing.expect(!isSuppressedByDisabled("selected"));
}
