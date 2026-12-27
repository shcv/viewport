// viewer_core.zig — shared viewer-side machinery for the slot/cell model.
//
// Mirrors ../../../src/viewer/viewer-core.ts. Encapsulates:
//   - SlotTable ownership: DEFINE validation with atomic failure reported
//     via an ERROR-shaped OutMessage.
//   - Theme population (standard tokens) and per-slot user overrides.
//   - Input cells: viewer-side InputEvents map onto standard cell writes;
//     subscribed cells emit UPDATE. This is the only app-facing input
//     path (input unification, 2026-07-06).
//   - Subscription policy: per-subscription rate limiting (maxRateHz,
//     leading+trailing), trailing debounce (debounceMs), latest|batch
//     coalescing, and attach-on-occurrence snapshots. Occurrence cells
//     are never rate-limited, dropped, or coalesced.
//   - Preference cells: SUBSCRIBE is the elicitation.
//   - Viewer-set node states (hover/focus/pressed …) merged with
//     app-set props.states for slot resolution (statesFor).
//
// Deviation from the TS reference (deliberate): the TS implementation
// schedules policy deliveries with `setTimeout`. Zig has no event loop
// here, so time is modeled explicitly: `writeCell` takes a `now_ms`
// timestamp and `tick(now_ms)` is the caller's responsibility to invoke
// periodically (or before reading results in tests) to fire due
// throttle/debounce deliveries. This makes policy behavior deterministic
// and testable without real sleeps.

const std = @import("std");
const Allocator = std.mem.Allocator;
const expr_mod = @import("../core/expr.zig");
const slots_mod = @import("../core/slots.zig");
const slot_table_mod = @import("../core/slot_table.zig");
const types = @import("../core/types.zig");

const CellValue = expr_mod.CellValue;
const RawObject = expr_mod.RawObject;
const RawField = expr_mod.RawField;
const RawScalar = expr_mod.RawScalar;
const Editor = @import("editor.zig").Editor;
const SlotTable = slot_table_mod.SlotTable;

// ── Wire-facing shapes (protocol-agnostic; the transport layer maps
// these onto actual DEFINE/SUBSCRIBE/UPDATE/ERROR wire messages) ──────

pub const Coalesce = enum { latest, batch };

pub const Subscription = struct {
    slot: u32,
    max_rate_hz: ?f64 = null,
    debounce_ms: ?u32 = null,
    coalesce: Coalesce = .latest,
    /// Slots to snapshot into each delivery's attach map. Borrowed for
    /// the duration of handleSubscribe(); ViewerCore copies what it needs.
    attach: []const u32 = &.{},
};

pub const AttachValue = union(enum) {
    number: f64,
    string: []const u8,
    boolean: bool,
    raw: RawObject,

    fn deinit(self: *const AttachValue, allocator: Allocator) void {
        switch (self.*) {
            .string => |s| allocator.free(s),
            .raw => |r| r.deinit(allocator),
            else => {},
        }
    }
};

pub const AttachEntry = struct {
    slot: u32,
    value: AttachValue,
};

/// A single cell write, ready for the transport layer to carry as UPDATE.
/// Owns `value` and `attach` (free with `deinit`).
pub const CellUpdate = struct {
    slot: u32,
    value: RawObject,
    seq: u64,
    attach: []AttachEntry = &.{},

    pub fn deinit(self: *const CellUpdate, allocator: Allocator) void {
        self.value.deinit(allocator);
        for (self.attach) |*a| a.value.deinit(allocator);
        allocator.free(self.attach);
    }

    /// Deep-copy, for callers that need to retain an update past the
    /// duration of the emit() callback it arrived in.
    pub fn clone(self: CellUpdate, allocator: Allocator) !CellUpdate {
        const attach = try allocator.alloc(AttachEntry, self.attach.len);
        var built: usize = 0;
        errdefer {
            for (attach[0..built]) |*a| a.value.deinit(allocator);
            allocator.free(attach);
        }
        for (self.attach, 0..) |a, i| {
            const value: AttachValue = switch (a.value) {
                .string => |s| .{ .string = try allocator.dupe(u8, s) },
                .raw => |r| .{ .raw = try r.clone(allocator) },
                .number => |n| .{ .number = n },
                .boolean => |b| .{ .boolean = b },
            };
            attach[i] = .{ .slot = a.slot, .value = value };
            built += 1;
        }
        return .{ .slot = self.slot, .value = try self.value.clone(allocator), .seq = self.seq, .attach = attach };
    }
};

pub const ErrorPayload = struct {
    code: []const u8,
    message: []const u8,
    slot: ?u32 = null,
};

pub const OutMessage = union(enum) {
    /// Borrowed for the duration of the emit() call.
    update: []const CellUpdate,
    error_msg: ErrorPayload,
};

pub const EmitFn = *const fn (ctx: ?*anyopaque, msg: OutMessage) void;

// ── Preferences ─────────────────────────────────────────────────────

pub const PrefValue = union(enum) {
    number: f64,
    string: []const u8,
    boolean: bool,
};

fn defaultPreferences(allocator: Allocator) !std.AutoHashMap(u32, PrefValue) {
    var map = std.AutoHashMap(u32, PrefValue).init(allocator);
    try map.put(@intFromEnum(slots_mod.PreferenceCell.color_scheme), .{ .string = "light" });
    try map.put(@intFromEnum(slots_mod.PreferenceCell.reduced_motion), .{ .string = "no-preference" });
    try map.put(@intFromEnum(slots_mod.PreferenceCell.contrast), .{ .string = "no-preference" });
    try map.put(@intFromEnum(slots_mod.PreferenceCell.forced_colors), .{ .string = "none" });
    try map.put(@intFromEnum(slots_mod.PreferenceCell.reduced_transparency), .{ .string = "no-preference" });
    try map.put(@intFromEnum(slots_mod.PreferenceCell.time_zone), .{ .string = "UTC" });
    try map.put(@intFromEnum(slots_mod.PreferenceCell.utc_offset), .{ .number = 0 });
    try map.put(@intFromEnum(slots_mod.PreferenceCell.hour_cycle), .{ .number = 24 });
    try map.put(@intFromEnum(slots_mod.PreferenceCell.letter_widths), .{ .string = "" });
    try map.put(@intFromEnum(slots_mod.PreferenceCell.bold_text), .{ .boolean = false });
    try map.put(@intFromEnum(slots_mod.PreferenceCell.text_scale), .{ .number = 0 });
    return map;
}

// ── Subscription policy state ───────────────────────────────────────

const PolicyMode = enum { none, throttle, debounce };

const ActiveSubscription = struct {
    sub: Subscription,
    attach_slots: []u32, // owned copy of sub.attach
    mode: PolicyMode = .none,
    deadline_ms: ?i64 = null,
    window_ms: f64 = 0,
    pending: std.ArrayList(CellUpdate) = .empty,

    fn deinit(self: *ActiveSubscription, allocator: Allocator) void {
        for (self.pending.items) |*u| u.deinit(allocator);
        self.pending.deinit(allocator);
        allocator.free(self.attach_slots);
    }
};

// ── Viewer-set node states ──────────────────────────────────────────

const HOVER: u8 = 1 << 0;
const FOCUS: u8 = 1 << 1;
const FOCUS_VISIBLE: u8 = 1 << 2;
const PRESSED: u8 = 1 << 3;
const WINDOW_ACTIVE: u8 = 1 << 4;
const DRAGGED: u8 = 1 << 5;

fn bitName(bit: u8) []const u8 {
    return switch (bit) {
        HOVER => "hover",
        FOCUS => "focus",
        FOCUS_VISIBLE => "focus-visible",
        PRESSED => "pressed",
        WINDOW_ACTIVE => "window-active",
        DRAGGED => "dragged",
        else => unreachable,
    };
}

pub const Modality = enum { keyboard, pointer, touch };

// ── ViewerCore ───────────────────────────────────────────────────────

pub const ViewerCore = struct {
    allocator: Allocator,
    slots: SlotTable,

    subscriptions: std.AutoHashMap(u32, ActiveSubscription),
    cell_seqs: std.AutoHashMap(u32, u64),
    /// nodeId → bitmask of active viewer-set states.
    viewer_states: std.AutoHashMap(u32, u8),
    hover_node: ?u32 = null,
    /// Where the pointer was last seen, for its shape.
    pointer: ?[2]f32 = null,
    focus_node: ?u32 = null,
    pressed_node: ?u32 = null,
    modality: Modality = .keyboard,
    modifiers: u32 = 0,
    editor: ?Editor = null,
    /// Recently left fields with something to undo, oldest first. See
    /// Router.reconcile for when these are dropped.
    parked: std.ArrayList(Editor) = .empty,
    keyboard_pressed: ?u32 = null,

    emit_fn: EmitFn,
    emit_ctx: ?*anyopaque,

    preferences: std.AutoHashMap(u32, PrefValue),
    theme_is_dark: bool = false,
    /// Colors of slots by state, valid for `colors_revision`. See paint.zig.
    colors: std.AutoHashMapUnmanaged(u64, ?@import("raster.zig").RGBA) = .empty,
    colors_revision: u64 = 0,

    pub fn init(allocator: Allocator, emit_fn: EmitFn, emit_ctx: ?*anyopaque) !ViewerCore {
        var self = ViewerCore{
            .allocator = allocator,
            .slots = SlotTable.init(allocator),
            .subscriptions = std.AutoHashMap(u32, ActiveSubscription).init(allocator),
            .cell_seqs = std.AutoHashMap(u32, u64).init(allocator),
            .viewer_states = std.AutoHashMap(u32, u8).init(allocator),
            .emit_fn = emit_fn,
            .emit_ctx = emit_ctx,
            .preferences = try defaultPreferences(allocator),
        };
        const theme = try slot_table_mod.buildTheme(allocator, false);
        defer slot_table_mod.freeThemeEntries(allocator, theme);
        var changed = try self.slots.applyTheme(theme);
        changed.deinit();
        return self;
    }

    pub fn deinit(self: *ViewerCore) void {
        if (self.editor) |*ed| ed.deinit();
        self.forgetEdits();
        self.parked.deinit(self.allocator);
        var it = self.subscriptions.valueIterator();
        while (it.next()) |active| active.deinit(self.allocator);
        self.subscriptions.deinit();
        self.cell_seqs.deinit();
        self.viewer_states.deinit();
        self.preferences.deinit();
        self.colors.deinit(self.allocator);
        self.slots.deinit();
    }

    // ── Message handling ─────────────────────────────────────────────

    /// Handle an app DEFINE. Returns true if accepted; on rejection emits
    /// an error_msg OutMessage describing why (atomic: the slot keeps its
    /// previous value). `value` is the wire-shaped `SlotValue` (the same
    /// type carried by `types.DefineMessage`) — this is the single
    /// entrypoint through which DEFINE writes reach the SlotTable; there
    /// is no parallel slot store.
    pub fn handleDefine(self: *ViewerCore, slot: u32, value: types.SlotValue) !bool {
        var result = try self.slots.define(slot, value, .app);
        defer result.changed.deinit();
        if (!result.ok) {
            const err = result.err.?;
            self.emit_fn(self.emit_ctx, .{ .error_msg = .{
                .code = @tagName(err.code),
                .message = err.message,
                .slot = err.slot,
            } });
            return false;
        }
        return true;
    }

    /// Handle SUBSCRIBE: register interest; answer preference cells and
    /// already-valued input cells now (a single UPDATE with any answers).
    pub fn handleSubscribe(self: *ViewerCore, subscriptions: []const Subscription, unsubscribe: []const u32) !void {
        for (unsubscribe) |slot| {
            if (self.subscriptions.fetchRemove(slot)) |kv| {
                var active = kv.value;
                active.deinit(self.allocator);
            }
        }

        var answers: std.ArrayList(CellUpdate) = .empty;
        defer {
            for (answers.items) |*u| u.deinit(self.allocator);
            answers.deinit(self.allocator);
        }

        for (subscriptions) |sub| {
            if (!slots_mod.isSubscribable(sub.slot)) {
                self.emit_fn(self.emit_ctx, .{ .error_msg = .{
                    .code = "subscribe_invalid",
                    .message = "slot is not a subscribable viewer-owned cell",
                    .slot = sub.slot,
                } });
                continue;
            }
            if (self.subscriptions.fetchRemove(sub.slot)) |kv| {
                var old = kv.value;
                old.deinit(self.allocator);
            }
            const attach_slots = try self.allocator.dupe(u32, sub.attach);
            try self.subscriptions.put(sub.slot, .{ .sub = sub, .attach_slots = attach_slots });

            // Preference cells: subscribing IS the elicitation.
            if (sub.slot >= @intFromEnum(slots_mod.PreferenceCell.color_scheme) and self.preferences.contains(sub.slot)) {
                const seq = self.nextSeq(sub.slot);
                const pref = self.preferences.get(sub.slot).?;
                var fields_buf: [1]RawField = undefined;
                fields_buf[0] = .{ .key = "value", .value = prefToScalar(pref) };
                try self.setCellRaw(sub.slot, &fields_buf, seq);
                const stored = self.slots.get(sub.slot).?;
                try answers.append(self.allocator, .{ .slot = sub.slot, .value = try stored.cell.raw.clone(self.allocator), .seq = seq });
                continue;
            }
            // Input cells with a current value: deliver immediately.
            if (self.slots.get(sub.slot)) |stored| {
                if (stored.* == .cell and stored.cell == .raw) {
                    try answers.append(self.allocator, .{
                        .slot = sub.slot,
                        .value = try stored.cell.raw.clone(self.allocator),
                        .seq = self.cell_seqs.get(sub.slot) orelse 0,
                    });
                }
            }
        }

        if (answers.items.len > 0) {
            self.emit_fn(self.emit_ctx, .{ .update = answers.items });
        }
    }

    // ── Input → cells + viewer-set states ────────────────────────────

    /// Map a viewer-side InputEvent onto standard input-cell writes and
    /// viewer-set node states. `now_ms` drives the delivery-policy clock.
    pub fn processInputEvent(self: *ViewerCore, event: types.InputEvent, now_ms: i64) !void {
        const IC = slots_mod.InputCell;
        if (event.modifiers) |flags| {
            if (self.modifiers != flags) {
                self.modifiers = flags;
                try self.writeCell(@intFromEnum(IC.modifier_state), &.{.{ .key = "modifiers", .value = .{ .number = @floatFromInt(flags) } }}, now_ms);
            }
        }
        switch (event.kind) {
            .click => {
                try self.setModality(if (event.pointer_type == .touch) .touch else .pointer, now_ms);
                try self.writeClick(event, now_ms);
            },
            .pointer_down => {
                self.cancelPress();
                try self.setModality(if (event.pointer_type == .touch) .touch else .pointer, now_ms);
                if (self.pressed_node) |prev| self.clearState(prev, PRESSED);
                self.pressed_node = event.target;
                if (self.pressed_node) |n| try self.addState(n, PRESSED);
                try self.writePointerPosition(event, now_ms);
            },
            .pointer_up => {
                try self.setModality(if (event.pointer_type == .touch) .touch else .pointer, now_ms);
                const was_pressed = self.pressed_node;
                if (was_pressed) |p| self.clearState(p, PRESSED);
                self.pressed_node = null;
                try self.writePointerPosition(event, now_ms);
                if (was_pressed != null and event.target != null and was_pressed.? == event.target.?) {
                    try self.writeClick(event, now_ms);
                }
            },
            .pointer_move => {
                try self.setModality(if (event.pointer_type == .touch) .touch else .pointer, now_ms);
                try self.writePointerPosition(event, now_ms);
            },
            .hover => {
                if (self.hover_node) |prev| self.clearState(prev, HOVER);
                self.hover_node = event.target;
                if (self.hover_node) |n| try self.addState(n, HOVER);
                var fields: [1]RawField = .{.{ .key = "target", .value = optId(event.target) }};
                try self.writeCell(@intFromEnum(IC.hover_target), &fields, now_ms);
            },
            .focus => {
                if (self.focus_node != event.target) {
                    self.cancelKeyboardPress();
                    self.endEditing();
                }
                if (self.focus_node) |prev| {
                    self.clearState(prev, FOCUS);
                    self.clearState(prev, FOCUS_VISIBLE);
                }
                self.focus_node = event.target;
                if (self.focus_node) |n| {
                    try self.addState(n, FOCUS);
                    if (self.modality == .keyboard) try self.addState(n, FOCUS_VISIBLE);
                }
                var fields: [1]RawField = .{.{ .key = "target", .value = optId(event.target) }};
                try self.writeCell(@intFromEnum(IC.focused_node), &fields, now_ms);
            },
            .blur => {
                self.cancelKeyboardPress();
                self.endEditing();
                if (self.focus_node) |prev| {
                    self.clearState(prev, FOCUS);
                    self.clearState(prev, FOCUS_VISIBLE);
                }
                self.focus_node = null;
                var fields: [1]RawField = .{.{ .key = "target", .value = .null_val }};
                try self.writeCell(@intFromEnum(IC.focused_node), &fields, now_ms);
            },
            .key => {
                try self.setModality(.keyboard, now_ms);
                const phase = (event.phase orelse types.KeyPhase.press).toString();
                var fields: [3]RawField = .{
                    .{ .key = "key", .value = .{ .string = event.key_name orelse "" } },
                    .{ .key = "phase", .value = .{ .string = phase } },
                    .{ .key = "target", .value = optId(self.focus_node) },
                };
                try self.writeCell(@intFromEnum(IC.key), &fields, now_ms);
            },
            .value_change => {
                var fields: [3]RawField = .{
                    .{ .key = "target", .value = optId(event.target) },
                    .{ .key = "text", .value = .{ .string = event.value orelse "" } },
                    .{ .key = "source", .value = .{ .string = @tagName(event.source) } },
                };
                try self.writeCell(@intFromEnum(IC.text_commit), &fields, now_ms);
            },
            .scroll => {
                var fields: [3]RawField = .{
                    .{ .key = "target", .value = optId(event.target) },
                    .{ .key = "scrollTop", .value = .{ .number = event.scroll_top orelse 0 } },
                    .{ .key = "scrollLeft", .value = .{ .number = event.scroll_left orelse 0 } },
                };
                try self.writeCell(@intFromEnum(IC.scroll_position), &fields, now_ms);
            },
            .canvas_pointer, .canvas_key => {}, // deferred with the canvas subsystem (§6.2)
        }
    }

    const PARKED_MAX = 8;

    /// Leave the field. Its undo history waits for the user to come back.
    pub fn endEditing(self: *ViewerCore) void {
        var ed = self.editor orelse return;
        self.editor = null;
        if (!ed.hasHistory()) return ed.deinit();
        ed.cancelPreedit();
        ed.typing = false;
        if (self.parked.items.len == PARKED_MAX) {
            var old = self.parked.orderedRemove(0);
            old.deinit();
        }
        self.parked.append(self.allocator, ed) catch ed.deinit();
    }

    /// The history of a field left earlier, if its value is still the same.
    pub fn resumeEditing(self: *ViewerCore, id: u32, value: []const u8, multiline: bool) ?Editor {
        for (self.parked.items, 0..) |ed, i| {
            if (ed.id != id) continue;
            var found = self.parked.orderedRemove(i);
            if (found.multiline == multiline and std.mem.eql(u8, found.current.text, value)) return found;
            found.deinit();
            return null;
        }
        return null;
    }

    /// Drop the history of every field except the focused one. Call this
    /// when fields with the same IDs start to show a different object.
    pub fn forgetEdits(self: *ViewerCore) void {
        for (self.parked.items) |*ed| ed.deinit();
        self.parked.clearRetainingCapacity();
    }

    /// The window is no longer active. Stop anything in progress, but keep
    /// the focused field, its selection and its history for the return.
    pub fn deactivate(self: *ViewerCore) void {
        self.cancelPress();
        if (self.editor) |*ed| {
            ed.cancelPreedit();
            ed.typing = false;
            ed.caret_visible = false;
        }
    }

    pub fn editorFor(self: *ViewerCore, id: u32) ?*Editor {
        if (self.editor) |*ed| {
            if (ed.id == id and self.focus_node == id) return ed;
        }
        return null;
    }

    pub fn cancelPress(self: *ViewerCore) void {
        self.cancelKeyboardPress();
        if (self.pressed_node) |id| self.clearState(id, PRESSED);
        self.pressed_node = null;
    }

    pub fn cancelKeyboardPress(self: *ViewerCore) void {
        if (self.keyboard_pressed) |id| self.clearState(id, PRESSED);
        self.keyboard_pressed = null;
    }

    pub fn pressKey(self: *ViewerCore, id: u32) !void {
        self.cancelPress();
        self.keyboard_pressed = id;
        try self.addState(id, PRESSED);
    }

    /// A keyboard activation must keep the keyboard modality and outline.
    pub fn activate(self: *ViewerCore, id: u32, now_ms: i64) !void {
        try self.writeClick(.{ .kind = .click, .target = id }, now_ms);
    }

    fn writeClick(self: *ViewerCore, event: types.InputEvent, now_ms: i64) !void {
        var fields: [5]RawField = .{
            .{ .key = "target", .value = optId(event.target) },
            .{ .key = "x", .value = .{ .number = event.x orelse 0 } },
            .{ .key = "y", .value = .{ .number = event.y orelse 0 } },
            .{ .key = "button", .value = .{ .number = @floatFromInt(event.button orelse 0) } },
            .{ .key = "clickCount", .value = .{ .number = @floatFromInt(event.click_count) } },
        };
        try self.writeCell(@intFromEnum(slots_mod.InputCell.click), &fields, now_ms);
    }

    fn writePointerPosition(self: *ViewerCore, event: types.InputEvent, now_ms: i64) !void {
        var fields: [4]RawField = .{
            .{ .key = "x", .value = .{ .number = event.x orelse 0 } },
            .{ .key = "y", .value = .{ .number = event.y orelse 0 } },
            .{ .key = "target", .value = optId(event.target) },
            .{ .key = "buttons", .value = .{ .number = @floatFromInt(event.buttons orelse 0) } },
        };
        try self.writeCell(@intFromEnum(slots_mod.InputCell.pointer_position), &fields, now_ms);
    }

    pub fn setModality(self: *ViewerCore, modality: Modality, now_ms: i64) !void {
        if (self.modality == modality) return;
        self.modality = modality;
        var fields: [1]RawField = .{.{ .key = "modality", .value = .{ .string = @tagName(modality) } }};
        try self.writeCell(@intFromEnum(slots_mod.InputCell.input_modality), &fields, now_ms);
    }

    // ── Cell writes + subscription delivery policy ───────────────────

    /// Write a viewer-owned cell; deliver UPDATE to a subscriber under
    /// its delivery policy. `fields` excludes `seq` — it is appended
    /// automatically. `now_ms` is the caller-supplied clock reading.
    pub fn writeCell(self: *ViewerCore, slot: u32, fields: []const RawField, now_ms: i64) !void {
        const seq = self.nextSeq(slot);
        try self.setCellRaw(slot, fields, seq);

        const active = self.subscriptions.getPtr(slot) orelse return;
        const stored = self.slots.get(slot).?;
        const value = try stored.cell.raw.clone(self.allocator);
        const attach = try self.snapshotAttach(active.attach_slots);
        var update = CellUpdate{ .slot = slot, .value = value, .seq = seq, .attach = attach };

        if (slots_mod.isOccurrenceCell(slot) or (active.sub.max_rate_hz == null and active.sub.debounce_ms == null)) {
            self.emitOne(&update);
            update.deinit(self.allocator);
            return;
        }

        if (active.sub.debounce_ms) |ms| {
            try self.queue(active, update);
            active.deadline_ms = now_ms + @as(i64, ms);
            active.mode = .debounce;
            return;
        }

        const window_ms = 1000.0 / active.sub.max_rate_hz.?;
        if (active.deadline_ms == null) {
            self.emitOne(&update);
            update.deinit(self.allocator);
            active.deadline_ms = now_ms + @as(i64, @intFromFloat(window_ms));
            active.mode = .throttle;
            active.window_ms = window_ms;
        } else {
            try self.queue(active, update);
        }
    }

    /// Advance the delivery-policy clock: fires any throttle window
    /// closes / settled debounces whose deadline has passed.
    pub fn tick(self: *ViewerCore, now_ms: i64) !void {
        var it = self.subscriptions.valueIterator();
        while (it.next()) |active| {
            const deadline = active.deadline_ms orelse continue;
            if (deadline > now_ms) continue;
            switch (active.mode) {
                .debounce => {
                    active.deadline_ms = null;
                    active.mode = .none;
                    self.drain(active);
                },
                .throttle => {
                    active.deadline_ms = null;
                    if (active.pending.items.len > 0) {
                        self.drain(active);
                        active.deadline_ms = now_ms + @as(i64, @intFromFloat(active.window_ms));
                    } else {
                        active.mode = .none;
                    }
                },
                .none => {},
            }
        }
    }

    /// Deliver anything held by rate policies now (shutdown, tests).
    pub fn flushPending(self: *ViewerCore) void {
        var it = self.subscriptions.valueIterator();
        while (it.next()) |active| {
            active.deadline_ms = null;
            active.mode = .none;
            self.drain(active);
        }
    }

    /// Cancel policy timers and drop pending deliveries (no emission).
    pub fn dispose(self: *ViewerCore) void {
        var it = self.subscriptions.valueIterator();
        while (it.next()) |active| {
            active.deadline_ms = null;
            active.mode = .none;
            for (active.pending.items) |*u| u.deinit(self.allocator);
            active.pending.clearRetainingCapacity();
        }
    }

    // ── Viewer-side user actions ─────────────────────────────────────

    /// Switch the built-in theme (a local re-resolve, never wire traffic).
    /// Caller owns the returned changed-slot set.
    pub fn setTheme(self: *ViewerCore, dark: bool) !std.AutoHashMap(u32, void) {
        self.theme_is_dark = dark;
        const theme = try slot_table_mod.buildTheme(self.allocator, dark);
        defer slot_table_mod.freeThemeEntries(self.allocator, theme);
        return self.slots.applyTheme(theme);
    }

    /// Per-slot user override (atomic substitution); null clears. User
    /// overrides are always `.cell`-kind (colors/tokens); the wrapping is
    /// internal to keep this API in terms of `CellValue`.
    pub fn setUserOverride(self: *ViewerCore, slot: u32, value: ?CellValue) !std.AutoHashMap(u32, void) {
        const wrapped: ?types.SlotValue = if (value) |v| .{ .cell = v } else null;
        const result = try self.slots.override(slot, wrapped);
        return result.changed;
    }

    /// Change a preference (viewer-side user action). Notifies subscribed
    /// apps only.
    pub fn setPreference(self: *ViewerCore, slot: u32, value: PrefValue, now_ms: i64) !void {
        try self.preferences.put(slot, value);
        if (self.subscriptions.contains(slot)) {
            var fields: [1]RawField = .{.{ .key = "value", .value = prefToScalar(value) }};
            try self.writeCell(slot, &fields, now_ms);
        }
    }

    // ── State + resolution for renderers ─────────────────────────────

    /// Active states for a node: app-set (props.states) + viewer-set.
    /// Appends into `out` (caller-owned ArrayList); app_states entries and
    /// viewer-set names are both static/borrowed — no allocation needed
    /// beyond the list itself.
    pub fn statesFor(self: *const ViewerCore, node_id: u32, app_states: []const []const u8, out: *std.ArrayList([]const u8), allocator: Allocator) !void {
        try out.appendSlice(allocator, app_states);
        const mask = self.viewer_states.get(node_id) orelse return;
        var bit: u8 = 1;
        while (bit != 0) : (bit <<= 1) {
            if (mask & bit != 0) try out.append(allocator, bitName(bit));
            if (bit == 0x80) break;
        }
    }

    // ── Internals ────────────────────────────────────────────────────

    fn setCellRaw(self: *ViewerCore, slot: u32, fields: []const RawField, seq: u64) !void {
        var buf: [8]RawField = undefined;
        std.debug.assert(fields.len < buf.len);
        @memcpy(buf[0..fields.len], fields);
        buf[fields.len] = .{ .key = "seq", .value = .{ .number = @floatFromInt(seq) } };
        const raw = RawObject{ .fields = buf[0 .. fields.len + 1] };
        var changed = try self.slots.setCell(slot, raw);
        changed.deinit();
    }

    fn queue(self: *ViewerCore, active: *ActiveSubscription, update: CellUpdate) !void {
        if (active.sub.coalesce == .latest) {
            for (active.pending.items) |*u| u.deinit(self.allocator);
            active.pending.clearRetainingCapacity();
            try active.pending.append(self.allocator, update);
        } else {
            try active.pending.append(self.allocator, update);
        }
    }

    fn drain(self: *ViewerCore, active: *ActiveSubscription) void {
        if (active.pending.items.len == 0) return;
        self.emit_fn(self.emit_ctx, .{ .update = active.pending.items });
        for (active.pending.items) |*u| u.deinit(self.allocator);
        active.pending.clearRetainingCapacity();
    }

    fn emitOne(self: *ViewerCore, update: *const CellUpdate) void {
        const slice: [1]CellUpdate = .{update.*};
        self.emit_fn(self.emit_ctx, .{ .update = &slice });
    }

    fn snapshotAttach(self: *ViewerCore, attach_slots: []const u32) ![]AttachEntry {
        if (attach_slots.len == 0) return &.{};
        var out: std.ArrayList(AttachEntry) = .empty;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        for (attach_slots) |slot| {
            const resolved = try self.slots.resolve(arena_state.allocator(), slot, &.{});
            const value: AttachValue = switch (resolved) {
                .none, .legacy => continue,
                .number => |n| .{ .number = n },
                .boolean => |b| .{ .boolean = b },
                .string => |s| .{ .string = try self.allocator.dupe(u8, s) },
                .raw => |r| .{ .raw = try r.clone(self.allocator) },
            };
            try out.append(self.allocator, .{ .slot = slot, .value = value });
        }
        return out.toOwnedSlice(self.allocator);
    }

    fn addState(self: *ViewerCore, node_id: u32, bit: u8) !void {
        const gop = try self.viewer_states.getOrPut(node_id);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* |= bit;
    }

    fn clearState(self: *ViewerCore, node_id: u32, bit: u8) void {
        if (self.viewer_states.getPtr(node_id)) |mask| {
            mask.* &= ~bit;
            if (mask.* == 0) _ = self.viewer_states.remove(node_id);
        }
    }

    fn nextSeq(self: *ViewerCore, slot: u32) u64 {
        const next = (self.cell_seqs.get(slot) orelse 0) + 1;
        self.cell_seqs.put(slot, next) catch {};
        return next;
    }
};

fn optId(id: ?u32) RawScalar {
    if (id) |v| return .{ .number = @floatFromInt(v) };
    return .null_val;
}

fn prefToScalar(pref: PrefValue) RawScalar {
    return switch (pref) {
        .number => |n| .{ .number = n },
        .string => |s| .{ .string = s },
        .boolean => |b| .{ .boolean = b },
    };
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;

const RecordingSink = struct {
    updates: std.ArrayList(struct { slot: u32, seq: u64 }) = .empty,
    errors: std.ArrayList([]const u8) = .empty,
    allocator: Allocator,

    fn init(allocator: Allocator) RecordingSink {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *RecordingSink) void {
        self.updates.deinit(self.allocator);
        self.errors.deinit(self.allocator);
    }

    fn emit(ctx: ?*anyopaque, msg: OutMessage) void {
        const self: *RecordingSink = @ptrCast(@alignCast(ctx.?));
        switch (msg) {
            .update => |updates| {
                for (updates) |u| self.updates.append(self.allocator, .{ .slot = u.slot, .seq = u.seq }) catch {};
            },
            .error_msg => |e| {
                self.errors.append(self.allocator, e.code) catch {};
            },
        }
    }
};

test "occurrence cell delivers immediately with no subscription policy" {
    const a = testing.allocator;
    var sink = RecordingSink.init(a);
    defer sink.deinit();
    var core = try ViewerCore.init(a, RecordingSink.emit, &sink);
    defer core.deinit();

    try core.handleSubscribe(&.{.{ .slot = @intFromEnum(slots_mod.InputCell.click) }}, &.{});
    try core.processInputEvent(.{ .kind = .click, .target = 3, .x = 4, .y = 8 }, 0);

    try testing.expectEqual(@as(usize, 1), sink.updates.items.len);
    try testing.expectEqual(@intFromEnum(slots_mod.InputCell.click), sink.updates.items[0].slot);
}

test "occurrence cells are never coalesced even under a rate policy" {
    const a = testing.allocator;
    var sink = RecordingSink.init(a);
    defer sink.deinit();
    var core = try ViewerCore.init(a, RecordingSink.emit, &sink);
    defer core.deinit();

    try core.handleSubscribe(&.{.{ .slot = @intFromEnum(slots_mod.InputCell.click), .max_rate_hz = 1 }}, &.{});
    try core.processInputEvent(.{ .kind = .click, .target = 1 }, 0);
    try core.processInputEvent(.{ .kind = .click, .target = 1 }, 1);
    try core.processInputEvent(.{ .kind = .click, .target = 1 }, 2);

    try testing.expectEqual(@as(usize, 3), sink.updates.items.len);
}

test "maxRateHz: leading write delivers immediately, trailing holds until tick" {
    const a = testing.allocator;
    var sink = RecordingSink.init(a);
    defer sink.deinit();
    var core = try ViewerCore.init(a, RecordingSink.emit, &sink);
    defer core.deinit();

    const pointer = @intFromEnum(slots_mod.InputCell.pointer_position);
    try core.handleSubscribe(&.{.{ .slot = pointer, .max_rate_hz = 10 }}, &.{}); // 100ms window

    try core.processInputEvent(.{ .kind = .pointer_move, .x = 1, .y = 1 }, 0);
    try testing.expectEqual(@as(usize, 1), sink.updates.items.len); // leading

    try core.processInputEvent(.{ .kind = .pointer_move, .x = 2, .y = 2 }, 10);
    try testing.expectEqual(@as(usize, 1), sink.updates.items.len); // held

    try core.tick(50); // before window close (100ms)
    try testing.expectEqual(@as(usize, 1), sink.updates.items.len);

    try core.tick(100); // window closes: trailing value delivers
    try testing.expectEqual(@as(usize, 2), sink.updates.items.len);
}

test "debounceMs delivers only after the value has been quiet" {
    const a = testing.allocator;
    var sink = RecordingSink.init(a);
    defer sink.deinit();
    var core = try ViewerCore.init(a, RecordingSink.emit, &sink);
    defer core.deinit();

    const scroll = @intFromEnum(slots_mod.InputCell.scroll_position);
    try core.handleSubscribe(&.{.{ .slot = scroll, .debounce_ms = 100 }}, &.{});

    try core.processInputEvent(.{ .kind = .scroll, .scroll_top = 10 }, 0);
    try testing.expectEqual(@as(usize, 0), sink.updates.items.len);

    try core.processInputEvent(.{ .kind = .scroll, .scroll_top = 20 }, 50);
    try core.tick(100); // deadline was reset to 50+100=150, not yet due
    try testing.expectEqual(@as(usize, 0), sink.updates.items.len);

    try core.tick(150);
    try testing.expectEqual(@as(usize, 1), sink.updates.items.len);
}

test "subscribing to a non-subscribable slot errors" {
    const a = testing.allocator;
    var sink = RecordingSink.init(a);
    defer sink.deinit();
    var core = try ViewerCore.init(a, RecordingSink.emit, &sink);
    defer core.deinit();

    try core.handleSubscribe(&.{.{ .slot = 5 }}, &.{});
    try testing.expectEqual(@as(usize, 1), sink.errors.items.len);
    try testing.expectEqualStrings("subscribe_invalid", sink.errors.items[0]);
}

test "subscribing to a preference cell answers immediately" {
    const a = testing.allocator;
    var sink = RecordingSink.init(a);
    defer sink.deinit();
    var core = try ViewerCore.init(a, RecordingSink.emit, &sink);
    defer core.deinit();

    try core.handleSubscribe(&.{.{ .slot = @intFromEnum(slots_mod.PreferenceCell.color_scheme) }}, &.{});
    try testing.expectEqual(@as(usize, 1), sink.updates.items.len);
}

test "attach snapshots the current value of another cell" {
    const a = testing.allocator;
    var sink = RecordingSink.init(a);
    defer sink.deinit();
    var core = try ViewerCore.init(a, RecordingSink.emit, &sink);
    defer core.deinit();

    // Seed pointer position, then subscribe click with attach=[pointer_position].
    try core.processInputEvent(.{ .kind = .pointer_move, .x = 9, .y = 9 }, 0);
    const attach_slots = [_]u32{@intFromEnum(slots_mod.InputCell.pointer_position)};
    try core.handleSubscribe(&.{.{ .slot = @intFromEnum(slots_mod.InputCell.click), .attach = &attach_slots }}, &.{});

    try core.processInputEvent(.{ .kind = .click, .target = 1, .x = 9, .y = 9 }, 1);
    try testing.expectEqual(@as(usize, 1), sink.updates.items.len);
}

test "handleDefine rejects a reserved slot with an error" {
    const a = testing.allocator;
    var sink = RecordingSink.init(a);
    defer sink.deinit();
    var core = try ViewerCore.init(a, RecordingSink.emit, &sink);
    defer core.deinit();

    const ok = try core.handleDefine(5, .{ .cell = .{ .number = 1 } });
    try testing.expect(!ok);
    try testing.expectEqual(@as(usize, 1), sink.errors.items.len);
}

test "handleDefine accepts an app-slot expression cell and it resolves through the SlotTable" {
    const a = testing.allocator;
    var sink = RecordingSink.init(a);
    defer sink.deinit();
    var core = try ViewerCore.init(a, RecordingSink.emit, &sink);
    defer core.deinit();

    const ok = try core.handleDefine(256, .{ .cell = .{ .number = 42 } });
    try testing.expect(ok);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const resolved = try core.slots.resolve(arena.allocator(), 256, &.{});
    try testing.expectEqual(@as(f64, 42), resolved.number);
}

test "handleDefine update to a dependency propagates through an app expression cell" {
    const a = testing.allocator;
    var sink = RecordingSink.init(a);
    defer sink.deinit();
    var core = try ViewerCore.init(a, RecordingSink.emit, &sink);
    defer core.deinit();

    try testing.expect(try core.handleDefine(256, .{ .cell = .{ .number = 10 } }));
    const args = try a.alloc(CellValue, 2);
    args[0] = .{ .expr = .{ .op = try a.dupe(u8, "ref"), .args = try a.dupe(CellValue, &.{.{ .number = 256 }}) } };
    args[1] = .{ .number = 5 };
    var sum = CellValue{ .expr = .{ .op = try a.dupe(u8, "add"), .args = args } };
    defer sum.deinit(a);
    try testing.expect(try core.handleDefine(257, .{ .cell = sum }));

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const before = try core.slots.resolve(arena.allocator(), 257, &.{});
    try testing.expectEqual(@as(f64, 15), before.number);

    // Redefining the dependency (256) must recompute the dependent (257).
    try testing.expect(try core.handleDefine(256, .{ .cell = .{ .number = 20 } }));
    const after = try core.slots.resolve(arena.allocator(), 257, &.{});
    try testing.expectEqual(@as(f64, 25), after.number);
}

test "a DEFINE-written app slot feeds a subscription's attach snapshot" {
    // App slots (>=256) are never themselves subscribable (SUBSCRIBE only
    // covers viewer-owned input/preference cells, 128-255), so "DEFINE
    // overwrites a subscribed slot" can't arise directly. The real
    // interaction is via `attach`: a subscription on a viewer-owned
    // occurrence cell can snapshot an app-defined slot, so a DEFINE that
    // changes that slot is observed on the next delivery — proving
    // DEFINE-written data and SUBSCRIBE/UPDATE delivery share one store.
    const AttachSink = struct {
        last_attach_number: ?f64 = null,
        count: usize = 0,

        fn emit(ctx: ?*anyopaque, msg: OutMessage) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (msg) {
                .update => |updates| {
                    for (updates) |u| {
                        self.count += 1;
                        for (u.attach) |entry| {
                            if (entry.slot == 256 and entry.value == .number) self.last_attach_number = entry.value.number;
                        }
                    }
                },
                .error_msg => {},
            }
        }
    };

    const a = testing.allocator;
    var sink = AttachSink{};
    var core = try ViewerCore.init(a, AttachSink.emit, &sink);
    defer core.deinit();

    try testing.expect(try core.handleDefine(256, .{ .cell = .{ .number = 1 } }));
    const attach_slots = [_]u32{256};
    try core.handleSubscribe(&.{.{ .slot = @intFromEnum(slots_mod.InputCell.click), .attach = &attach_slots }}, &.{});

    try core.processInputEvent(.{ .kind = .click, .target = 1 }, 0);
    try testing.expectEqual(@as(usize, 1), sink.count);
    try testing.expectEqual(@as(f64, 1), sink.last_attach_number.?);

    try testing.expect(try core.handleDefine(256, .{ .cell = .{ .number = 2 } }));
    try core.processInputEvent(.{ .kind = .click, .target = 1 }, 1);
    try testing.expectEqual(@as(usize, 2), sink.count);
    try testing.expectEqual(@as(f64, 2), sink.last_attach_number.?);
}

test "focus sets focus-visible only for keyboard modality" {
    const a = testing.allocator;
    var sink = RecordingSink.init(a);
    defer sink.deinit();
    var core = try ViewerCore.init(a, RecordingSink.emit, &sink);
    defer core.deinit();

    try core.processInputEvent(.{ .kind = .focus, .target = 42 }, 0);

    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(a);
    try core.statesFor(42, &.{}, &out, a);
    var has_focus_visible = false;
    for (out.items) |s| {
        if (std.mem.eql(u8, s, "focus-visible")) has_focus_visible = true;
    }
    try testing.expect(has_focus_visible);
}

test "pointer modality suppresses focus-visible" {
    const a = testing.allocator;
    var sink = RecordingSink.init(a);
    defer sink.deinit();
    var core = try ViewerCore.init(a, RecordingSink.emit, &sink);
    defer core.deinit();

    try core.processInputEvent(.{ .kind = .click, .target = 1 }, 0); // sets pointer modality
    try core.processInputEvent(.{ .kind = .focus, .target = 42 }, 1);

    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(a);
    try core.statesFor(42, &.{}, &out, a);
    for (out.items) |s| {
        try testing.expect(!std.mem.eql(u8, s, "focus-visible"));
    }
}

test "press released on the same node synthesizes a click" {
    const a = testing.allocator;
    var sink = RecordingSink.init(a);
    defer sink.deinit();
    var core = try ViewerCore.init(a, RecordingSink.emit, &sink);
    defer core.deinit();

    try core.handleSubscribe(&.{.{ .slot = @intFromEnum(slots_mod.InputCell.click) }}, &.{});
    try core.processInputEvent(.{ .kind = .pointer_down, .target = 7, .buttons = 1 }, 0);
    try core.processInputEvent(.{ .kind = .pointer_up, .target = 7, .buttons = 0 }, 1);

    try testing.expectEqual(@as(usize, 1), sink.updates.items.len);
}

test "press released off the node does not click" {
    const a = testing.allocator;
    var sink = RecordingSink.init(a);
    defer sink.deinit();
    var core = try ViewerCore.init(a, RecordingSink.emit, &sink);
    defer core.deinit();

    try core.handleSubscribe(&.{.{ .slot = @intFromEnum(slots_mod.InputCell.click) }}, &.{});
    try core.processInputEvent(.{ .kind = .pointer_down, .target = 7, .buttons = 1 }, 0);
    try core.processInputEvent(.{ .kind = .pointer_up, .target = 9, .buttons = 0 }, 1);

    try testing.expectEqual(@as(usize, 0), sink.updates.items.len);
}

test "flushPending drains a debounced value without waiting for the deadline" {
    const a = testing.allocator;
    var sink = RecordingSink.init(a);
    defer sink.deinit();
    var core = try ViewerCore.init(a, RecordingSink.emit, &sink);
    defer core.deinit();

    const scroll = @intFromEnum(slots_mod.InputCell.scroll_position);
    try core.handleSubscribe(&.{.{ .slot = scroll, .debounce_ms = 1000 }}, &.{});
    try core.processInputEvent(.{ .kind = .scroll, .scroll_top = 5 }, 0);
    try testing.expectEqual(@as(usize, 0), sink.updates.items.len);

    core.flushPending();
    try testing.expectEqual(@as(usize, 1), sink.updates.items.len);
}

test "dispose drops pending deliveries without emitting" {
    const a = testing.allocator;
    var sink = RecordingSink.init(a);
    defer sink.deinit();
    var core = try ViewerCore.init(a, RecordingSink.emit, &sink);
    defer core.deinit();

    const scroll = @intFromEnum(slots_mod.InputCell.scroll_position);
    try core.handleSubscribe(&.{.{ .slot = scroll, .debounce_ms = 1000 }}, &.{});
    try core.processInputEvent(.{ .kind = .scroll, .scroll_top = 5 }, 0);
    core.dispose();
    try testing.expectEqual(@as(usize, 0), sink.updates.items.len);
}

test "setTheme changes resolved token colors" {
    const a = testing.allocator;
    var sink = RecordingSink.init(a);
    defer sink.deinit();
    var core = try ViewerCore.init(a, RecordingSink.emit, &sink);
    defer core.deinit();

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const light = try core.slots.resolve(arena.allocator(), @intFromEnum(slots_mod.TokenSlot.surface), &.{});

    var changed = try core.setTheme(true);
    changed.deinit();
    const dark = try core.slots.resolve(arena.allocator(), @intFromEnum(slots_mod.TokenSlot.surface), &.{});
    try testing.expect(!std.mem.eql(u8, light.string, dark.string));
}
