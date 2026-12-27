// types.zig — Core Viewport protocol types.
//
// These types mirror the TypeScript definitions in src/core/types.ts
// and form the shared language between apps, protocol backends, viewers,
// and the test harness.

const std = @import("std");
const Allocator = std.mem.Allocator;
const expr_mod = @import("expr.zig");

// ── Wire format constants ──────────────────────────────────────────

pub const MAGIC: u16 = 0x5650; // ASCII 'VP'
pub const PROTOCOL_VERSION: u8 = 4;

/// Session ID for messages outside any session (e.g. viewer-initiated).
pub const SESSION_NONE: u64 = 0;

// ── Message types ──────────────────────────────────────────────────

pub const MessageType = enum(u8) {
    define = 0x01,
    tree = 0x02,
    patch = 0x03,
    data = 0x04,
    /// RETIRED (input unification, 2026-07-06): 0x05 is reserved; apps
    /// receive input only via UPDATE on subscribed cells. Kept for decode
    /// tolerance until wire freeze.
    input = 0x05,
    env = 0x06,
    region = 0x07,
    audio = 0x08,
    canvas = 0x09,
    schema = 0x0a,
    error_msg = 0x0b,
    update = 0x0c,
    subscribe = 0x0d,
};

// ── Frame header ───────────────────────────────────────────────────

pub const FrameHeader = struct {
    magic: u16,
    version: u8,
    msg_type: MessageType,
    length: u32, // payload size in bytes (LE)
    session: u64 = SESSION_NONE, // 64-bit session ID (LE)
    seq: u64 = 0, // monotonic counter within a session (LE)
};

// ── Node types ─────────────────────────────────────────────────────

pub const NodeType = enum {
    box,
    text,
    scroll,
    input,
    image,
    canvas,
    separator,

    pub fn toString(self: NodeType) []const u8 {
        return switch (self) {
            .box => "box",
            .text => "text",
            .scroll => "scroll",
            .input => "input",
            .image => "image",
            .canvas => "canvas",
            .separator => "separator",
        };
    }

    pub fn fromString(s: []const u8) ?NodeType {
        const map = std.StaticStringMap(NodeType).initComptime(.{
            .{ "box", .box },
            .{ "text", .text },
            .{ "scroll", .scroll },
            .{ "input", .input },
            .{ "image", .image },
            .{ "canvas", .canvas },
            .{ "separator", .separator },
        });
        return map.get(s);
    }
};

// ── Enums for node properties ──────────────────────────────────────

pub const Direction = enum {
    row,
    column,
};

pub const Justify = enum {
    start,
    end,
    center,
    between,
    around,
    evenly,
};

pub const Align = enum {
    start,
    end,
    center,
    stretch,
    baseline,
};

/// From 100 (thin) to 900 (black). Any number between is allowed.
pub const FontWeight = enum(u16) {
    light = 300,
    normal = 400,
    medium = 500,
    semibold = 600,
    bold = 700,
    _,

    /// For faces that only come in two weights.
    pub fn heavy(w: FontWeight) bool {
        return @intFromEnum(w) >= 600;
    }
};

pub const TextDecoration = enum {
    none,
    underline,
    strikethrough,
};

pub const TextOverflow = enum { wrap, clip, ellipsis, shrink, scroll };

pub const TextAlign = enum {
    left,
    center,
    right,
};

/// Embedded controls expose meaning even when built from plain boxes.
/// These names are local metadata, independent of the wire registry.
/// Logical range for a slider. The app owns the value and commits a
/// proposed adjustment when its model accepts it.
pub const ValueRange = struct {
    min: f32 = 0,
    max: f32 = 100,
    step: f32 = 1,
    value: f32,
    /// Splitters measure the leading pane in percent of the parent
    /// track. A stacked pair has a horizontal divider moving vertically.
    split: ?struct { track: u32, stacked: bool } = null,

    pub fn valid(r: ValueRange) bool {
        return std.math.isFinite(r.value) and std.math.isFinite(r.min) and std.math.isFinite(r.max) and
            std.math.isFinite(r.step) and r.step > 0 and r.max > r.min and std.math.isFinite((r.max - r.min) / r.step);
    }

    pub fn snap(r: ValueRange, value: f32) f32 {
        if (!r.valid() or !std.math.isFinite(value)) return r.value;
        if (value <= r.min) return r.min;
        if (value >= r.max) return r.max;
        return std.math.clamp(r.min + r.step * @round((value - r.min) / r.step), r.min, r.max);
    }
};

pub const InputMode = enum { text, decimal, numeric, tel, search, email, url };

pub const Role = enum { button, textbox, checkbox, radio, combobox, listbox, option, tab, tablist, group, heading, img, dialog, status, slider, separator, menu, menuitem, grid, rowgroup, row, columnheader, rowheader, gridcell, tree, treeitem, list, listitem, tooltip };

/// Optional collection semantics. Indices and levels are one-based. Zero
/// means unspecified. Counts include any rows outside a virtual window.
pub const CollectionInfo = struct {
    rows: u32 = 0,
    columns: u32 = 0,
    row: u32 = 0,
    column: u32 = 0,
    level: u32 = 0,
    position: u32 = 0,
    size: u32 = 0,
    sort: ?enum { ascending, descending } = null,
    branch: bool = false,
    active: u32 = 0,
    controls: u32 = 0,
};
pub const Icon = enum { check, chevron_down, chevron_right, plus, minus, undo, redo, save, fit, plan, cube, split, close, grid, home, arrow_left, arrow_right, settings, menu, edit, folder, typography };

/// What an image element shows.
pub const Picture = union(enum) {
    /// One that every viewer has.
    icon: Icon,
    /// A slot with a picture that the app supplied.
    slot: u32,

    pub fn builtin(p: ?Picture) ?Icon {
        const set = p orelse return null;
        return if (set == .icon) set.icon else null;
    }
};

/// How a picture fills its box without changing its proportions, except
/// `fill`, which stretches it.
pub const Fit = enum { contain, cover, fill };

/// Everything a scroll area could show, and where the part that is built
/// starts in it. The scroll position counts from that part, so it stays exact
/// in very long lists. Zero sizes are measured instead.
pub const Extent = struct { width: f32 = 0, height: f32 = 0, x: f32 = 0, y: f32 = 0 };

/// Puts an element beside or over another one, instead of in the flow of its
/// parent, where it takes no space. It keeps its place there for keys, state
/// and the Tab order. One with a `layer` always stays inside the window.
/// viewer/place.zig decides.
pub const Place = struct {
    /// Which side of the anchor, or over it. One with a layer moves to the
    /// opposite side if that has more room and it needs it.
    side: enum { below, above, right, left, over } = .below,
    /// Along that side, or from left to right when over it. `fill` takes the
    /// anchor's size.
    @"align": Line = .start,
    /// From top to bottom, only when over it.
    align_y: Line = .start,
    /// The distance from the anchor, or from its edges inwards when over it.
    gap: f32 = 0,
    /// By default, the element it is declared in.
    anchor: ?u32 = null,
    /// A point to use instead, from the top left of the anchor.
    x: ?f32 = null,
    y: ?f32 = null,

    pub const Line = enum { start, center, end, fill };

    /// The window as an anchor. No element has this ID.
    pub const WINDOW: u32 = 0;
};

/// Yes or no, set by the app, and no by default. These travel as bits, so
/// their order must stay as it is.
pub const Flags = packed struct(u16) {
    /// Nothing below its layer takes input.
    modal: bool = false,
    /// The pointer goes through it and what is in it. With a layer, it takes
    /// no other input either.
    pass_through: bool = false,
    /// A button that stays pressed.
    toggle: bool = false,
    multiline: bool = false,
    /// A password. Shown as dots, never copied or read out.
    secret: bool = false,
    /// Pressing it leaves the active editor and its selection in place, as
    /// formatting buttons need.
    preserve_focus: bool = false,
    /// A window of its own, for another app in this one. Needs a layer. What is
    /// in it is cut off at its edges and placed inside it, and something modal
    /// in it holds up nothing else.
    window: bool = false,
    /// While it has the focus it gets every key, also Tab, Enter and those that
    /// type something. For a terminal or an editor of the app's own. Give the
    /// user another way out of it. See `Ui.keystroke`.
    keys: bool = false,
    /// From a newer version.
    rest: u8 = 0,
};

pub const Corner = enum(u2) {
    round,
    /// Straight across, from where a round one begins to where it ends.
    cut,
    /// As without a radius.
    square,
    /// From a newer version. Drawn round.
    _,
};

pub const Corners = packed struct(u8) {
    top_left: Corner = .round,
    top_right: Corner = .round,
    bottom_right: Corner = .round,
    bottom_left: Corner = .round,

    pub fn all(kind: Corner) Corners {
        return .{ .top_left = kind, .top_right = kind, .bottom_right = kind, .bottom_left = kind };
    }

    /// Zero if all are round.
    pub fn bits(c: ?Corners) u8 {
        return @bitCast(c orelse Corners{});
    }
};

/// An outline of any form, in place of an element's box: the background fills
/// it and the border runs along it. It does not clip what is inside.
pub const Shape = struct {
    /// Pairs of x and y. The first is where the first outline begins.
    points: []const f32 = &.{},
    steps: []const Step = &.{},
    /// The size it was drawn for. It is made to fit the element, in the middle,
    /// and a line keeps its width. Zero: points are in units from the top left.
    width: f32 = 0,
    height: f32 = 0,

    /// How to go on from the last point, and how many points that takes. For
    /// lines and curves this is also the degree.
    pub const Step = enum(u8) {
        /// Begin another outline there.
        move = 0,
        line = 1,
        quadratic = 2,
        cubic = 3,
        /// Back to where the outline began. Takes no points.
        close = 4,
    };
};

/// How an element is drawn, with everything inside it, compared to where layout
/// put it. Layout and input ignore this.
pub const Pose = struct {
    opacity: f32 = 1,
    x: f32 = 0,
    y: f32 = 0,
    /// Around its center, or that of its `source`.
    scale: f32 = 1,
};

/// How long a change of an element's pose, background or border color takes, in
/// milliseconds. Only for elements that a later frame can recognize: those
/// with a key, or an ID below 2^30.
pub const Transition = struct {
    duration: f32 = 150,
    delay: f32 = 0,
    easing: Easing = .out,
    /// Also when the layout puts it somewhere else in its parent. Not for
    /// scrolling, a new size of the window, or a move of the parent.
    glide: bool = false,

    pub const Easing = enum {
        /// Fast at first.
        out,
        in_out,
        linear,
        /// Gets going, then slows down. Interrupted, it keeps its speed and
        /// turns, so it suits what the user can change half way.
        spring,
    };

    /// How much of it is done, from 0 to 1, this long after it began.
    pub fn progress(how: Transition, passed: f64) f32 {
        if (!(how.duration > 0)) return 1;
        const delay = if (std.math.isFinite(how.delay)) how.delay else 0;
        return @floatCast(std.math.clamp((passed - delay) / how.duration, 0, 1));
    }

    /// Where something is that began `d` away from its goal with a speed `v`:
    /// `d * away + v * drift` away from it. Its speed is `d * pull + v * keep`.
    pub const Step = struct { away: f32 = 0, drift: f32 = 0, pull: f32 = 0, keep: f32 = 0 };

    pub fn step(how: Transition, passed: f64) Step {
        const p = how.progress(passed);
        if (p >= 1) return .{};
        const u = 1 - p;
        const first = p < 0.5;
        return switch (how.easing) {
            .linear => .{ .away = u, .pull = -1 / how.duration },
            .out => .{ .away = u * u * u, .pull = -3 * u * u / how.duration },
            .in_out => .{ .away = if (first) 1 - 4 * p * p * p else 4 * u * u * u, .pull = -12 * (if (first) p * p else u * u) / how.duration },
            // Critically damped: the fastest that does not swing. At the end a
            // thousandth is left.
            .spring => spring: {
                const w = 9.2 / how.duration;
                const time = p * how.duration;
                const e = @exp(-w * time);
                break :spring .{ .away = (1 + w * time) * e, .drift = time * e, .pull = -w * w * time * e, .keep = (1 - w * time) * e };
            },
        };
    }
};

/// Names as in CSS.
pub const Cursor = enum {
    default,
    pointer,
    text,
    crosshair,
    grab,
    grabbing,
    move,
    ew_resize,
    ns_resize,
    nwse_resize,
    nesw_resize,
    not_allowed,
    wait,
    none,

    pub fn name(c: Cursor) []const u8 {
        return switch (c) {
            inline else => |tag| comptime name: {
                var out = @tagName(tag)[0..].*;
                for (&out) |*b| if (b.* == '_') {
                    b.* = '-';
                };
                const done = out;
                break :name &done;
            },
        };
    }
};

pub const Interactive = enum {
    clickable,
    focusable,
};

// ── Spacing: uniform, 2-axis, or 4-sided ──────────────────────────

pub const Spacing = union(enum) {
    uniform: f32,
    axis: [2]f32, // [vertical, horizontal]
    sides: [4]f32, // [top, right, bottom, left]
};

// ── Dimension: number or string (e.g. "50%", "auto") ──────────────

pub const Dimension = union(enum) {
    number: f32,
    string: []const u8,
};

// ── Size rules ─────────────────────────────────────────────────────

/// One source for an element's width or height (viewer/constraints.zig). An element may
/// have several; earlier ones win if they cannot all hold.
pub const SizeRule = struct {
    axis: enum { width, height } = .width,
    bound: Bound = .at_least,
    source: Source,
    scale: f32 = 1,
    add: f32 = 0,

    pub const Bound = enum { at_least, at_most, equal };
    pub const Source = union(enum) {
        units: f32,
        /// What the element's content needs, before its own rules.
        natural_of: u32,
        /// The element's width after its rules, before the window is
        /// shared out.
        width_of: u32,
        /// The corresponding final height. Widths are solved first, so a
        /// height can follow wrapped text without feeding back into width.
        height_of: u32,
    };
};

// ── Border style ───────────────────────────────────────────────────

pub const BorderStyle = struct {
    /// One width, or one for each side. A side of zero has no line.
    width: ?Spacing = null,
    color: ?ColorRef = null,

    /// The width when all sides have the same one.
    pub fn even(b: BorderStyle) ?f32 {
        const s = b.sides();
        return if (s[0] == s[1] and s[0] == s[2] and s[0] == s[3]) s[0] else null;
    }

    /// The width along a shape, which has no sides: the first one.
    pub fn along(b: BorderStyle) f32 {
        return b.sides()[0];
    }

    /// The lines of a border whose sides differ, as x, y, width, height.
    /// Corners belong to the top and bottom, and stay square.
    pub fn lines(b: BorderStyle, x: f32, y: f32, w: f32, h: f32) [4][4]f32 {
        const s = b.sides();
        const top = @min(s[0], h);
        const bottom = @min(s[2], h - top);
        const right = @min(s[1], w);
        const left = @min(s[3], w - right);
        const inner = h - top - bottom;
        return .{
            .{ x, y, w, top },
            .{ x + w - right, y + top, right, inner },
            .{ x, y + h - bottom, w, bottom },
            .{ x, y + top, left, inner },
        };
    }

    /// Top, right, bottom, left.
    pub fn sides(b: BorderStyle) [4]f32 {
        var out: [4]f32 = switch (b.width orelse Spacing{ .uniform = 1 }) {
            .uniform => |v| @splat(v),
            .axis => |v| .{ v[0], v[1], v[0], v[1] },
            .sides => |v| v,
        };
        for (&out) |*v| v.* = if (std.math.isFinite(v.*)) @max(0, v.*) else 0;
        return out;
    }
};

// ── Shadow style ───────────────────────────────────────────────────

pub const ShadowStyle = struct {
    x: f32 = 0,
    y: f32 = 0,
    blur: f32 = 0,
    color: ColorRef = .{ .literal = "#00000040" },
};

// ── Effect ─────────────────────────────────────────────────────────

/// Colors part of an element with a function that the app supplied. The plain
/// color of that part shows until it is ready, and where there are no effects.
pub const Effect = struct {
    slot: u32,
    on: enum { background, border, text } = .background,
    /// Up to eight, which mean what the function makes of them.
    values: []const f32 = &.{},
};

// ── Text runs: inline styled spans within a text node ──────────────
//
// Mirrors ../../../src/core/text-runs.ts + the `TextRun` shape in
// src/core/types.ts (`{text, color?, weight?, italic?, decoration?}`).
// Additive: a text node with `content` set and no `runs` behaves exactly
// as before; `runs`, when present, wins (see core/text_runs.zig's
// `textOf`). `color` mirrors the TS `string | number` union (literal
// color string vs. slot ref) via `ColorRef`, as do node colors.

pub const ColorRef = union(enum) {
    literal: []const u8,
    slot: u32,

    /// A standard theme color, a `slots.TokenSlot`.
    pub fn token(t: anytype) ColorRef {
        return .{ .slot = @intFromEnum(t) };
    }
};

pub const TextRun = struct {
    text: []const u8,
    color: ?ColorRef = null,
    weight: ?FontWeight = null,
    italic: ?bool = null,
    decoration: ?TextDecoration = null,
};

// ── NodeProps: every property, as an app or the wire format gives it ─
//
// Which fields are relevant depends on the node type. Nullable fields
// use optionals so the wire format can omit them. The viewer does not keep
// this struct: see `Look`, `Own` and `Extra` below.

pub const NodeProps = struct {
    // Box layout
    direction: ?Direction = null,
    wrap: ?bool = null,
    justify: ?Justify = null,
    @"align": ?Align = null,
    gap: ?f32 = null,

    // Spacing
    padding: ?Spacing = null,

    // Visual
    border: ?BorderStyle = null,
    border_radius: ?f32 = null,
    /// What the radius does to each corner. All are round by default.
    corners: ?Corners = null,
    background: ?ColorRef = null,
    shadow: ?ShadowStyle = null,
    effect: ?Effect = null,
    pose: ?Pose = null,
    transition: ?Transition = null,
    /// The pose it starts from when it first appears, and the one it leaves in
    /// after it is gone. Both take the time of `transition`.
    enter: ?Pose = null,
    exit: ?Pose = null,

    // Sizing
    width: ?Dimension = null,
    height: ?Dimension = null,
    flex: ?f32 = null,
    min_width: ?f32 = null,
    min_height: ?f32 = null,
    max_width: ?f32 = null,
    max_height: ?f32 = null,
    /// Sizes that follow other elements. See viewer/constraints.zig.
    rules: ?[]const SizeRule = null,

    // Text
    content: ?[]const u8 = null,
    /// A named face (viewer/faces.zig), such as "mono". `size` and `weight`
    /// on the node win over the face's.
    face: ?[]const u8 = null,
    size: ?f32 = null,
    weight: ?FontWeight = null,
    color: ?ColorRef = null,
    decoration: ?TextDecoration = null,
    text_align: ?TextAlign = null,
    /// Local text fitting. Scroll uses scroll_left. Shrink stops at
    /// min_text_size logical units and clips any remaining excess.
    text_overflow: ?TextOverflow = null,
    min_text_size: ?f32 = null,
    /// Line height as a multiple of the resolved size.
    line_height: ?f32 = null,
    italic: ?bool = null,
    /// Styled inline spans; additive to `content` (see `ColorRef`/`TextRun`
    /// above). When present, `core/text_runs.zig`'s `textOf` joins these
    /// for the plain-text projection instead of using `content`.
    runs: ?[]const TextRun = null,

    // Scroll
    scroll_top: ?f32 = null,
    scroll_left: ?f32 = null,
    /// For a scroll area whose app builds only the part on screen.
    extent: ?Extent = null,
    /// The scroll areas that this one moves with, sideways and up and down: a
    /// table's header with its rows, or its fixed columns. The app still sets
    /// both positions. This tells a viewer that moves one of them by itself.
    scroll_left_with: ?u32 = null,
    scroll_top_with: ?u32 = null,
    /// The slot of a data schema. Rows sent for it belong to this area's text.
    schema: ?u32 = null,
    place: ?Place = null,
    /// Draws it over everything in lower layers, outside the clips of what it
    /// is in. Counts within the layer it is declared in, so what opens from a
    /// dialog is over it. Zero is no layer of its own. The names are the app's.
    layer: ?u8 = null,
    flags: ?Flags = null,
    /// The element it comes from. Its poses scale around that one, so it can
    /// grow from there and shrink back.
    source: ?u32 = null,
    shape: ?Shape = null,

    // Input
    input_mode: ?InputMode = null,
    value: ?[]const u8 = null,
    placeholder: ?[]const u8 = null,
    /// The most characters (Unicode code points) a person can enter.
    max_length: ?u32 = null,

    // Image
    picture: ?Picture = null,
    fit: ?Fit = null,

    // Accessibility and actions
    role: ?Role = null,
    collection: ?CollectionInfo = null,
    range: ?ValueRange = null,
    name: ?[]const u8 = null,
    description: ?[]const u8 = null,
    action: ?[]const u8 = null,

    // Interactive behaviors
    interactive: ?Interactive = null,
    /// Zero follows the order of the elements. Minus one leaves it out of
    /// the Tab order.
    tab_index: ?i32 = null,
    /// Pointer shape. By default it follows what the element does.
    cursor: ?Cursor = null,

    // Style slot reference
    style: ?u32 = null,

    // Text projection override
    text_alt: ?[]const u8 = null,

    /// App-set state keys active on this node (e.g. 'selected', 'disabled',
    /// 'invalid'). Viewer-set states (hover, focus, pressed, …) are tracked
    /// by ViewerCore and merged at slot-resolution time; they never appear
    /// here. See core/slots.zig for the standard state vocabulary.
    states: ?[]const []const u8 = null,

    /// Properties from a newer version, in the order they came. They are sent
    /// on as they are, and otherwise ignored.
    unknown_props: ?[]const UnknownProp = null,
};

// ── A property's place in the viewer ───────────────────────────────

/// How an element looks and is laid out. Elements of the same kind share one,
/// like a prototype. There is only one level: a look has no parent. To change
/// it for one element, take a private copy with `RenderNode.editLook`.
pub const Look = Part(&.{
    "direction",     "wrap",          "justify",     "align",      "gap",        "padding",
    "border",        "border_radius", "corners",     "background", "shadow",     "width",
    "height",        "flex",          "min_width",   "min_height", "max_width",  "max_height",
    "face",          "size",          "weight",      "color",      "decoration", "text_align",
    "text_overflow", "min_text_size", "line_height", "italic",     "fit",        "cursor",
    "pose",          "transition",    "enter",       "exit",       "effect",
});

/// What belongs to one element.
pub const Own = Part(&.{
    "content",     "name",       "value",      "placeholder", "description", "action",
    "states",      "role",       "picture",    "interactive", "tab_index",   "scroll_top",
    "scroll_left", "input_mode", "max_length", "flags",
});

/// What few elements have. Takes space only in those that do.
pub const Extra = Part(&.{
    "collection", "range", "runs", "rules", "text_alt", "extent", "schema", "style", "place", "layer", "source", "shape", "scroll_left_with", "scroll_top_with", "unknown_props",
});

pub const no_look: Look = .{};
pub const no_extra: Extra = .{};

comptime {
    // Every property has exactly one place.
    @setEvalBranchQuota(20_000);
    for (std.meta.fieldNames(NodeProps)) |name| {
        const places = @as(u32, @intFromBool(@hasField(Look, name))) + @intFromBool(@hasField(Own, name)) + @intFromBool(@hasField(Extra, name));
        if (places != 1) @compileError("give this property one place: " ++ name);
    }
}

fn Part(comptime names: []const []const u8) type {
    @setEvalBranchQuota(20_000);
    var field_types: [names.len]type = undefined;
    var attrs: [names.len]std.builtin.Type.StructField.Attributes = undefined;
    for (names, &field_types, &attrs) |name, *T, *attr| {
        T.* = @FieldType(NodeProps, name);
        attr.* = .{ .default_value_ptr = @ptrCast(&@as(T.*, null)) };
    }
    return @Struct(.auto, null, names, &field_types, &attrs);
}

/// The properties of `props` that belong in `T`.
pub fn part(comptime T: type, props: *const NodeProps) T {
    var out: T = undefined;
    inline for (std.meta.fields(T)) |f| @field(out, f.name) = @field(props, f.name);
    return out;
}

/// Whether `props` sets anything that belongs in `T`.
pub fn sets(comptime T: type, props: *const NodeProps) bool {
    inline for (std.meta.fields(T)) |f| if (@field(props, f.name) != null) return true;
    return false;
}

/// The number of a field, with the highest bit set if it belongs to the element
/// and not to its look. `raw` is the whole record from the message.
pub const UnknownProp = struct {
    key: u32,
    raw: []const u8,
};

// ── VNode: the virtual node tree apps produce ──────────────────────

pub const VNode = struct {
    id: u32,
    node_type: NodeType,
    props: NodeProps,
    children: []VNode,
};

// ── Computed layout ────────────────────────────────────────────────

pub const ComputedLayout = struct {
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,
};

// ── RenderNode: materialized node in the viewer ────────────────────

pub const Measured = struct {
    avail: [2]f32 = @splat(std.math.nan(f32)),
    size: [2]f32 = undefined,
    /// The size is the same at any width from its own up to `avail`.
    steady: bool = false,
};

pub const RenderNode = struct {
    id: u32,
    node_type: NodeType,
    /// It has a look or extra block to itself, which it may change and frees.
    owns: packed struct { look: bool = false, extra: bool = false } = .{},
    props: Own,
    /// Never null, so that reading needs no check.
    look: *const Look = &no_look,
    extra: *const Extra = &no_extra,
    children: std.ArrayList(*RenderNode),
    computed_layout: ?ComputedLayout,
    /// Other props borrow from the app. A local edit must outlive its
    /// editor (e.g. after a focus change) and is owned by the node.
    edited_value: ?[]u8 = null,
    /// Ephemeral surface stroke. Never serialized or included in layout.
    stroke_axis: ?[2]f32 = null,
    /// Sizes found during the current layout, for the last few questions.
    measured: [4]Measured = @splat(.{}),
    allocator: Allocator,

    pub fn init(allocator: Allocator, id: u32, node_type: NodeType, props: NodeProps) !RenderNode {
        var node: RenderNode = .{
            .id = id,
            .node_type = node_type,
            .props = part(Own, &props),
            .children = .empty,
            .computed_layout = null,
            .allocator = allocator,
        };
        errdefer node.deinit();
        if (sets(Look, &props)) (try node.editLook()).* = part(Look, &props);
        if (sets(Extra, &props)) (try node.editExtra()).* = part(Extra, &props);
        return node;
    }

    pub fn flags(self: *const RenderNode) Flags {
        return self.props.flags orelse .{};
    }

    pub fn layer(self: *const RenderNode) u8 {
        return self.extra.layer orelse 0;
    }

    /// Its look, to change for this element alone.
    pub fn editLook(self: *RenderNode) !*Look {
        if (!self.owns.look) {
            const copy = try self.allocator.create(Look);
            copy.* = self.look.*;
            self.look = copy;
            self.owns.look = true;
        }
        return @constCast(self.look);
    }

    pub fn editExtra(self: *RenderNode) !*Extra {
        if (!self.owns.extra) {
            const copy = try self.allocator.create(Extra);
            copy.* = self.extra.*;
            self.extra = copy;
            self.owns.extra = true;
        }
        return @constCast(self.extra);
    }

    /// Set the properties that `props` has and leave the others.
    pub fn merge(self: *RenderNode, props: *const NodeProps) !void {
        // Allocate first, so that a failure changes nothing.
        const look = if (sets(Look, props)) try self.editLook() else null;
        const extra = if (sets(Extra, props)) try self.editExtra() else null;
        overlay(Own, &self.props, props);
        if (look) |to| overlay(Look, to, props);
        if (extra) |to| overlay(Extra, to, props);
    }

    fn overlay(comptime T: type, to: *T, props: *const NodeProps) void {
        inline for (std.meta.fields(T)) |f| if (@field(props, f.name)) |v| {
            @field(to, f.name) = v;
        };
    }

    pub fn setEditedValue(self: *RenderNode, value: []const u8) !void {
        const copy = try self.allocator.dupe(u8, value);
        if (self.edited_value) |old| self.allocator.free(old);
        self.edited_value = copy;
        self.props.value = copy;
    }

    pub fn deinit(self: *RenderNode) void {
        if (self.edited_value) |old| self.allocator.free(old);
        if (self.owns.look) self.allocator.destroy(self.look);
        if (self.owns.extra) self.allocator.destroy(self.extra);
        for (self.children.items) |child| {
            child.deinit();
            self.allocator.destroy(child);
        }
        self.children.deinit(self.allocator);
    }

    pub fn addChild(self: *RenderNode, child: *RenderNode) !void {
        try self.children.append(self.allocator, child);
    }

    pub fn removeChildAt(self: *RenderNode, index: usize) ?*RenderNode {
        if (index >= self.children.items.len) return null;
        return self.children.orderedRemove(index);
    }

    pub fn insertChildAt(self: *RenderNode, index: usize, child: *RenderNode) !void {
        const clamped = @min(index, self.children.items.len);
        try self.children.insert(self.allocator, clamped, child);
    }
};

// ── RenderTree: the complete viewer state ──────────────────────────

pub const RenderTree = struct {
    root: ?*RenderNode,
    slots: std.AutoHashMap(u32, SlotValue),
    schemas: std.AutoHashMap(u32, SchemaColumns),
    data_rows: std.AutoHashMap(u32, DataRowList),
    node_index: std.AutoHashMap(u32, *RenderNode),
    allocator: Allocator,

    pub fn init(allocator: Allocator) RenderTree {
        return .{
            .root = null,
            .slots = std.AutoHashMap(u32, SlotValue).init(allocator),
            .schemas = std.AutoHashMap(u32, SchemaColumns).init(allocator),
            .data_rows = std.AutoHashMap(u32, DataRowList).init(allocator),
            .node_index = std.AutoHashMap(u32, *RenderNode).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *RenderTree) void {
        if (self.root) |root| {
            root.deinit();
            self.allocator.destroy(root);
        }
        self.slots.deinit();

        // Free schema column slices
        var schema_iter = self.schemas.valueIterator();
        while (schema_iter.next()) |cols| {
            self.allocator.free(cols.*);
        }
        self.schemas.deinit();

        // Free data row lists
        var data_iter = self.data_rows.valueIterator();
        while (data_iter.next()) |rows| {
            rows.deinit(self.allocator);
        }
        self.data_rows.deinit();

        self.node_index.deinit();
    }
};

// ── Schema ─────────────────────────────────────────────────────────

pub const ColumnType = enum {
    string,
    uint64,
    int64,
    float64,
    bool,
    timestamp,

    pub fn toString(self: ColumnType) []const u8 {
        return switch (self) {
            .string => "string",
            .uint64 => "uint64",
            .int64 => "int64",
            .float64 => "float64",
            .bool => "bool",
            .timestamp => "timestamp",
        };
    }
};

pub const SchemaColumn = struct {
    id: u32,
    name: []const u8,
    col_type: ColumnType,
    unit: ?[]const u8 = null,
    format: ?[]const u8 = null,
};

pub const SchemaColumns = []SchemaColumn;

// ── Data value: dynamically typed cell value ───────────────────────

pub const DataValue = union(enum) {
    string: []const u8,
    int: i64,
    uint: u64,
    float: f64,
    boolean: bool,
    null_val: void,
};

pub const DataRow = []DataValue;
pub const DataRowList = std.ArrayList(DataRow);

// ── Slot values ────────────────────────────────────────────────────

pub const SlotKind = enum {
    style,
    color,
    keybind,
    transition,
    text_size,
    schema,
    row_template,
    other,
    cell,
};

/// `SlotValue` is what a DEFINE carries and what `core/slot_table.zig`'s
/// `SlotTable` stores per slot (mirrors `../../../src/core/types.ts`'s
/// `SlotValue`, which is a union of the same legacy structural kinds plus
/// `CellSlot`). `.cell` is the slot kind behind theming tokens, derived
/// cells, input cells, and preference cells — the only kind `SlotTable`
/// validates (expression structure + DAG) and resolves through the
/// expression evaluator; every other kind is stored and returned as an
/// opaque passthrough value (`SlotTable.resolve`'s `.legacy` case), same
/// as the TS reference's `stored.kind !== 'cell'` branch.
pub const SlotValue = union(enum) {
    style: StyleSlot,
    color: ColorSlot,
    keybind: KeybindSlot,
    transition: TransitionSlot,
    text_size: TextSizeSlot,
    schema: SchemaSlotValue,
    row_template: RowTemplateSlot,
    other: OtherSlot,
    cell: expr_mod.CellValue,

    /// `.cell` owns heap data the same way `expr.CellValue` does and is
    /// freed accordingly. The legacy structural kinds are treated exactly
    /// as they always have been throughout this codebase (`VNode`/
    /// `NodeProps` included): borrowed string/slice data the caller keeps
    /// alive, never deep-cloned or freed by the container — so `deinit`
    /// is a no-op for them.
    pub fn deinit(self: *const SlotValue, allocator: Allocator) void {
        switch (self.*) {
            .cell => |*c| c.deinit(allocator),
            .style, .color, .keybind, .transition, .text_size, .schema, .row_template, .other => {},
        }
    }

    /// See `deinit`: `.cell` deep-clones; every other kind is a shallow
    /// (borrowing) copy, matching how the rest of the render tree already
    /// treats these string/slice fields.
    pub fn clone(self: SlotValue, allocator: Allocator) Allocator.Error!SlotValue {
        return switch (self) {
            .cell => |c| .{ .cell = try c.clone(allocator) },
            else => self,
        };
    }
};

pub const StyleSlot = struct {
    // Style slots contain arbitrary key/value pairs; for now store raw bytes
    raw: ?[]const u8 = null,
};

pub const ColorSlot = struct {
    role: []const u8,
    value: []const u8,
};

pub const KeybindSlot = struct {
    action: []const u8,
    key: []const u8,
};

pub const TransitionSlot = struct {
    role: []const u8,
    duration_ms: u32,
    easing: []const u8,
};

pub const TextSizeSlot = struct {
    role: []const u8,
    value: f32,
};

pub const SchemaSlotValue = struct {
    columns: []SchemaColumn,
};

pub const RowTemplateSlot = struct {
    schema_ref: u32, // slot ref
    // layout is a VNode tree but we store it opaquely for now
    layout_raw: ?[]const u8 = null,
};

pub const OtherSlot = struct {
    kind_name: []const u8,
    raw: ?[]const u8 = null,
};

// ── Patch operations ───────────────────────────────────────────────

pub const ChildInsert = struct {
    index: u32,
    node: VNode,
};

pub const ChildRemove = struct {
    index: u32,
};

pub const ChildMove = struct {
    from: u32,
    to: u32,
};

pub const PatchOp = struct {
    target: u32,
    set: ?NodeProps = null,
    children_insert: ?ChildInsert = null,
    children_remove: ?ChildRemove = null,
    children_move: ?ChildMove = null,
    remove: bool = false,
    replace: ?VNode = null,
    transition_ref: ?u32 = null,
};

// ── Input events ───────────────────────────────────────────────────

pub const InputKind = enum {
    click,
    hover,
    focus,
    blur,
    key,
    value_change,
    canvas_pointer,
    canvas_key,
    scroll,
    pointer_down,
    pointer_up,
    pointer_move,

    pub fn toString(self: InputKind) []const u8 {
        return switch (self) {
            .click => "click",
            .hover => "hover",
            .focus => "focus",
            .blur => "blur",
            .key => "key",
            .value_change => "value_change",
            .canvas_pointer => "canvas_pointer",
            .canvas_key => "canvas_key",
            .scroll => "scroll",
            .pointer_down => "pointer_down",
            .pointer_up => "pointer_up",
            .pointer_move => "pointer_move",
        };
    }
};

/// `key` event phase (viewer-side input vocabulary, §6.2).
pub const KeyPhase = enum {
    press,
    repeat,
    release,

    pub fn toString(self: KeyPhase) []const u8 {
        return switch (self) {
            .press => "press",
            .repeat => "repeat",
            .release => "release",
        };
    }
};

pub const TextSource = enum { keyboard, ime, paste, autocomplete };

/// Host key flags. This follows the GLFW order, independent of the host.
pub const Modifiers = struct {
    pub const shift = 1;
    pub const control = 2;
    pub const alt = 4;
    pub const meta = 8;
};

pub const InputEvent = struct {
    /// When absent retain the previous modifier state.
    modifiers: ?u32 = null,
    source: TextSource = .keyboard,
    pointer_type: enum { mouse, touch, pen } = .mouse,
    click_count: u32 = 1,
    target: ?u32 = null,
    kind: InputKind,
    key_name: ?[]const u8 = null,
    value: ?[]const u8 = null,
    x: ?f32 = null,
    y: ?f32 = null,
    button: ?u32 = null,
    /// pointer_down/up/move: bitmask (bit 0 = primary, 1 = secondary, 2 = middle).
    buttons: ?u32 = null,
    /// key events: press | repeat | release (defaults to press).
    phase: ?KeyPhase = null,
    action: ?[]const u8 = null,
    scroll_top: ?f32 = null,
    scroll_left: ?f32 = null,
};

// ── Environment info ───────────────────────────────────────────────

/// Mirrors `EnvInfo.textMetrics` (`src/core/types.ts`): which text stack the
/// viewer's layout/measurement runs on. See `specs/design-decisions.md` →
/// "Text metrics & shaping: hybrid canonical/platform" and
/// `viewer/text_stack.zig`'s `Kind`, which this is kept in sync with (an
/// additive `core/` mirror of that `viewer/`-layer enum: `core/` stays free
/// of any `viewer/` import).
pub const SizeUnit = enum { px, cell };

pub const TextMetrics = enum {
    canonical,
    platform,

    pub fn toString(self: TextMetrics) []const u8 {
        return switch (self) {
            .canonical => "canonical",
            .platform => "platform",
        };
    }

    pub fn fromString(s: []const u8) ?TextMetrics {
        if (std.mem.eql(u8, s, "canonical")) return .canonical;
        if (std.mem.eql(u8, s, "platform")) return .platform;
        return null;
    }
};

pub const EnvInfo = struct {
    viewport_version: u32 = 1,
    size_unit: ?SizeUnit = null,
    display_width: u32 = 800,
    display_height: u32 = 600,
    pixel_density: f32 = 1.0,
    physical_width_mm: ?f32 = null,
    physical_height_mm: ?f32 = null,
    gpu: bool = false,
    gpu_api: ?[]const u8 = null,
    color_depth: u32 = 24,
    video_decode: ?[]const []const u8 = null,
    remote: bool = false,
    latency_ms: f32 = 0,
    /// Which text stack the viewer's layout/measurement runs on (EnvKey 13,
    /// additive 2026-07-07 — see specs/protocol.md §1.4). `null` (the wire
    /// default, matching the TS reference's optional `textMetrics`) means
    /// "canonical" — a viewer that never sets this is on the deterministic
    /// bitmap-font stack. Set by `Viewer.setTextStack` (viewer/viewer.zig)
    /// to reflect which stack is actually active; decodeEnv in
    /// core/encoding.zig applies the absent-means-canonical default.
    text_metrics: ?TextMetrics = null,
};

// ── Protocol messages ──────────────────────────────────────────────

pub const ProtocolMessage = union(enum) {
    define: DefineMessage,
    tree: TreeMessage,
    patch: PatchMessage,
    data: DataMessage,
    input_msg: InputMessage,
    env: EnvMessage,
    schema: SchemaMessage,
    subscribe: SubscribeMessage,

    pub fn messageType(self: ProtocolMessage) MessageType {
        return switch (self) {
            .define => .define,
            .tree => .tree,
            .patch => .patch,
            .data => .data,
            .input_msg => .input,
            .env => .env,
            .schema => .schema,
            .subscribe => .subscribe,
        };
    }
};

// ── ERROR (§2.1) ────────────────────────────────────────────────────

pub const ErrorMessage = struct {
    code: []const u8,
    message: []const u8,
    slot: ?u32 = null,
    node: ?u32 = null,
};

// ── UPDATE (viewer→app cell-write carrier, §6.0) ───────────────────
//
// Wire-shaped mirror of viewer/viewer_core.zig's richer `CellUpdate`/
// `AttachEntry` (kept here, free of any viewer/-layer import, so core/
// stays leaf-level — same rationale as SubscribeMessage/CellSubscription
// above). `value`/attach-entry `value` reuse `expr.CellValue` (number/
// string/boolean cover every value UPDATE actually carries; `.expr`/
// `.compound`/`.raw` are unused here but cost nothing to allow, since the
// type already exists with clone/deinit).

pub const AttachEntryWire = struct {
    slot: u32,
    value: expr_mod.CellValue,

    pub fn deinit(self: *const AttachEntryWire, allocator: Allocator) void {
        self.value.deinit(allocator);
    }

    pub fn clone(self: AttachEntryWire, allocator: Allocator) Allocator.Error!AttachEntryWire {
        return .{ .slot = self.slot, .value = try self.value.clone(allocator) };
    }
};

pub const CellUpdateWire = struct {
    slot: u32,
    value: expr_mod.CellValue,
    seq: u32,
    attach: []const AttachEntryWire = &.{},

    pub fn deinit(self: *const CellUpdateWire, allocator: Allocator) void {
        self.value.deinit(allocator);
        for (self.attach) |*a| a.deinit(allocator);
        allocator.free(self.attach);
    }

    pub fn clone(self: CellUpdateWire, allocator: Allocator) Allocator.Error!CellUpdateWire {
        const attach = try allocator.alloc(AttachEntryWire, self.attach.len);
        var built: usize = 0;
        errdefer {
            for (attach[0..built]) |*a| a.deinit(allocator);
            allocator.free(attach);
        }
        for (self.attach, 0..) |a, i| {
            attach[i] = try a.clone(allocator);
            built += 1;
        }
        return .{ .slot = self.slot, .value = try self.value.clone(allocator), .seq = self.seq, .attach = attach };
    }
};

pub const UpdateMessage = struct {
    updates: []const CellUpdateWire,
};

// ── SUBSCRIBE (app→viewer cell-carrier registration, §6.0) ─────────
//
// Wire-shaped mirror of the richer viewer/viewer_core.zig types (kept
// here, free of any viewer/-layer import, so core/ stays leaf-level).
// viewer.zig converts these into viewer_core.Subscription when routing
// to ViewerCore.handleSubscribe.

pub const CoalesceMode = enum { latest, batch };

pub const CellSubscription = struct {
    slot: u32,
    max_rate_hz: ?f64 = null,
    debounce_ms: ?u32 = null,
    coalesce: CoalesceMode = .latest,
    attach: []const u32 = &.{},
};

pub const SubscribeMessage = struct {
    subscriptions: []const CellSubscription,
    unsubscribe: []const u32 = &.{},
};

pub const DefineMessage = struct {
    slot: u32,
    value: SlotValue,
};

pub const TreeMessage = struct {
    root: VNode,
};

pub const PatchMessage = struct {
    ops: []PatchOp,
    /// The last message from the viewer that this takes into account: the low
    /// 32 bits of the sequence number in its header.
    answers: ?u32 = null,
};

pub const DataMessage = struct {
    schema_ref: ?u32 = null,
    row: DataRow,
    /// Present only for a *dict-shaped* DATA row (../../../src/core/types.ts's
    /// `DataMessage.row: unknown[] | Record<string, unknown>`) — field names
    /// for each entry in `row`, positionally paired (`row_keys[i]` names
    /// `row[i]`). `DataRow` itself (`[]DataValue`) has no way to carry field
    /// names, and is shared with `RenderTree.data_rows` elsewhere in this
    /// codebase, so this additive side-array is the field-name carrier
    /// rather than widening `DataRow`'s element type. Null means a plain
    /// positional row (the common case — see specs/protocol.md §5).
    row_keys: ?[]const []const u8 = null,
};

pub const InputMessage = struct {
    event: InputEvent,
};

pub const EnvMessage = struct {
    env_info: EnvInfo,
};

pub const SchemaMessage = struct {
    slot: u32,
    columns: []SchemaColumn,
};

// ── Viewer metrics ─────────────────────────────────────────────────

pub const ViewerMetrics = struct {
    messages_processed: u64 = 0,
    bytes_received: u64 = 0,
    last_frame_time_ms: f64 = 0,
    peak_frame_time_ms: f64 = 0,
    avg_frame_time_ms: f64 = 0,
    memory_usage_bytes: u64 = 0,
    tree_node_count: u32 = 0,
    tree_depth: u32 = 0,
    slot_count: u32 = 0,
    data_row_count: u32 = 0,
};

// ── Render target ──────────────────────────────────────────────────

pub const RenderTarget = union(enum) {
    ansi: AnsiTarget,
    framebuffer: FramebufferTarget,
    headless: void,
    html: HtmlTarget,
};

pub const AnsiTarget = struct {
    fd: i32,
};

pub const FramebufferTarget = struct {
    ptr: usize,
};

pub const HtmlTarget = struct {
    container: []const u8,
};

// ── Screenshot result ──────────────────────────────────────────────

pub const ScreenshotFormat = enum {
    ansi,
    html,
    png,
    text,
};

pub const ScreenshotResult = struct {
    format: ScreenshotFormat,
    data: []const u8,
    width: u32,
    height: u32,
};

// ── Tests ──────────────────────────────────────────────────────────

test "NodeType roundtrip" {
    const types_to_test = [_]NodeType{ .box, .text, .scroll, .input, .image, .canvas, .separator };
    for (types_to_test) |nt| {
        const s = nt.toString();
        const parsed = NodeType.fromString(s);
        try std.testing.expectEqual(nt, parsed.?);
    }
}

test "FrameHeader size" {
    // The wire header is 24 bytes:
    // 2 magic + 1 version + 1 type + 4 length + 8 session + 8 seq
    try std.testing.expectEqual(@as(u16, 0x5650), MAGIC);
    try std.testing.expectEqual(@as(u8, 4), PROTOCOL_VERSION);
}

test "default NodeProps" {
    const props = NodeProps{};
    try std.testing.expect(props.direction == null);
    try std.testing.expect(props.content == null);
    try std.testing.expect(props.value == null);
}

test "MessageType values" {
    try std.testing.expectEqual(@as(u8, 0x01), @intFromEnum(MessageType.define));
    try std.testing.expectEqual(@as(u8, 0x02), @intFromEnum(MessageType.tree));
    try std.testing.expectEqual(@as(u8, 0x03), @intFromEnum(MessageType.patch));
    try std.testing.expectEqual(@as(u8, 0x04), @intFromEnum(MessageType.data));
    try std.testing.expectEqual(@as(u8, 0x05), @intFromEnum(MessageType.input));
    try std.testing.expectEqual(@as(u8, 0x06), @intFromEnum(MessageType.env));
    try std.testing.expectEqual(@as(u8, 0x0a), @intFromEnum(MessageType.schema));
    try std.testing.expectEqual(@as(u8, 0x0b), @intFromEnum(MessageType.error_msg));
    try std.testing.expectEqual(@as(u8, 0x0c), @intFromEnum(MessageType.update));
    try std.testing.expectEqual(@as(u8, 0x0d), @intFromEnum(MessageType.subscribe));
}

test "RenderNode init and deinit" {
    const allocator = std.testing.allocator;
    var node = try RenderNode.init(allocator, 1, .text, .{ .content = "hello" });
    defer node.deinit();

    try std.testing.expectEqual(@as(u32, 1), node.id);
    try std.testing.expectEqual(NodeType.text, node.node_type);
    try std.testing.expectEqualStrings("hello", node.props.content.?);
    try std.testing.expectEqual(@as(usize, 0), node.children.items.len);
}

test "RenderTree init and deinit" {
    const allocator = std.testing.allocator;
    var tree = RenderTree.init(allocator);
    defer tree.deinit();

    try std.testing.expect(tree.root == null);
    try std.testing.expectEqual(@as(u32, 0), tree.node_index.count());
}
