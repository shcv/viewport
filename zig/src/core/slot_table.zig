// slot_table.zig — the viewer-side slot store with expression cells,
// compound (state-keyed) values, themes, and user overrides.
//
// Mirrors ../../../src/core/slot-table.ts. Implements the settled
// decisions (design-decisions.md):
//   - Active slots: expression cells over other slots; DAG enforced at
//     DEFINE time with atomic failure (slot keeps its previous value).
//   - Compound values: state-keyed {states: {...}} with key-order
//     precedence and one-level 'default' fallback; `disabled` suppresses
//     hover/pressed/focus-visible unconditionally.
//   - Presentation authority: standard tokens (0–63) are viewer-populated
//     (theme); token values are viewer-private; user overrides are per-slot
//     atomic substitutions with no cascade.
//   - Invalid propagation: an expression that evaluates INVALID resolves
//     to the slot's last-good value for that state context, else null.
//
// Memory ownership: the table deep-clones every CellValue it stores (via
// CellValue.clone), so callers may free their own copies immediately
// after define()/override()/setCell(). deinit() frees everything the
// table owns.

const std = @import("std");
const Allocator = std.mem.Allocator;
const expr_mod = @import("expr.zig");
const slots_mod = @import("slots.zig");
const color_mod = @import("color.zig");
const types = @import("types.zig");

const CellValue = expr_mod.CellValue;
const ExprValue = expr_mod.ExprValue;
const EvalContext = expr_mod.EvalContext;
const SlotValue = types.SlotValue;

pub const SlotOrigin = enum { app, viewer, user };

pub const SlotErrorCode = enum {
    slot_reserved,
    define_invalid,
    define_cycle,
};

pub const SlotError = struct {
    code: SlotErrorCode,
    message: []const u8, // static string, never freed
    slot: u32,
};

pub const DefineResult = struct {
    ok: bool,
    err: ?SlotError = null,
    /// The defined slot plus all transitive dependents (for dirty
    /// marking). Caller owns; deinit() with the table's allocator.
    changed: std.AutoHashMap(u32, void),
};

/// What resolve() returns: a renderable scalar, a raw cell object (input
/// cells), a non-cell slot value (style/schema/... passthrough, mirroring
/// the TS reference's `stored.kind !== 'cell'` branch), or nothing (render
/// unstyled). Strings are valid only for the duration of the call that
/// produced them (see `buf` parameter on resolve()) — copy out if
/// retaining across calls.
pub const Resolved = union(enum) {
    number: f64,
    string: []const u8,
    boolean: bool,
    raw: *const expr_mod.RawObject,
    legacy: *const SlotValue,
    none: void,
};

const StateSet = []const []const u8;

pub const SlotTable = struct {
    allocator: Allocator,
    /// Committed values: app DEFINEs and viewer theme/cell writes. Stores
    /// the full `SlotValue` (mirroring the TS reference's `Map<number,
    /// SlotValue>`), not just the `.cell` kind — this is the ONE slot
    /// store: DEFINE, SUBSCRIBE/UPDATE, input-cell writes, expressions,
    /// and token/state resolution all resolve against it.
    values: std.AutoHashMap(u32, SlotValue),
    /// User overrides — checked before values, atomic per slot.
    overrides: std.AutoHashMap(u32, SlotValue),
    /// slot → slots its expression(s) reference.
    deps: std.AutoHashMap(u32, std.AutoHashMap(u32, void)),
    /// slot → slots that reference it.
    dependents: std.AutoHashMap(u32, std.AutoHashMap(u32, void)),
    /// Last successfully resolved scalar per (slot, sorted-states) key.
    last_good: std.StringHashMap(ExprValue),

    contrast_algorithm: color_mod.ContrastAlgorithm = .wcag2,
    /// Increases when a value that something may display changes. Resolved
    /// values can be kept until then.
    revision: u64 = 0,

    pub fn init(allocator: Allocator) SlotTable {
        return .{
            .allocator = allocator,
            .values = std.AutoHashMap(u32, SlotValue).init(allocator),
            .overrides = std.AutoHashMap(u32, SlotValue).init(allocator),
            .deps = std.AutoHashMap(u32, std.AutoHashMap(u32, void)).init(allocator),
            .dependents = std.AutoHashMap(u32, std.AutoHashMap(u32, void)).init(allocator),
            .last_good = std.StringHashMap(ExprValue).init(allocator),
        };
    }

    pub fn deinit(self: *SlotTable) void {
        var vit = self.values.valueIterator();
        while (vit.next()) |v| v.deinit(self.allocator);
        self.values.deinit();

        var oit = self.overrides.valueIterator();
        while (oit.next()) |v| v.deinit(self.allocator);
        self.overrides.deinit();

        var dit = self.deps.valueIterator();
        while (dit.next()) |set| set.deinit();
        self.deps.deinit();

        var dpit = self.dependents.valueIterator();
        while (dpit.next()) |set| set.deinit();
        self.dependents.deinit();

        var lgit = self.last_good.iterator();
        while (lgit.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.* == .string) self.allocator.free(entry.value_ptr.string);
        }
        self.last_good.deinit();
    }

    // ── Writes ────────────────────────────────────────────────────────

    /// Define a slot. App-origin defines into reserved ranges are
    /// rejected. `.cell` values are validated (expression structure +
    /// acyclicity) and failures are atomic: the slot keeps its previous
    /// value. Every other `SlotValue` kind (style/color/keybind/…) is an
    /// opaque passthrough — no validation, no dependency edges — mirroring
    /// the TS reference's `validateSlotValue`/`refsOf`, which are no-ops
    /// for anything but `{kind: 'cell'}`. `value` is cloned; caller
    /// retains ownership of the input.
    pub fn define(self: *SlotTable, slot: u32, value: SlotValue, origin: SlotOrigin) !DefineResult {
        if (origin == .app and slot < slots_mod.APP_SLOT_MIN) {
            return self.fail(slot, .slot_reserved, "slot is in the reserved range; apps may only DEFINE app slots");
        }

        var refs = std.AutoHashMap(u32, void).init(self.allocator);
        defer refs.deinit();

        if (value == .cell) {
            if (expr_mod.validateCellValue(&value.cell)) |_| {
                return self.fail(slot, .define_invalid, "invalid cell value structure");
            }
            try expr_mod.collectRefs(&value.cell, &refs);

            if (refs.contains(slot)) {
                return self.fail(slot, .define_cycle, "slot references itself");
            }
            var rit = refs.keyIterator();
            while (rit.next()) |ref| {
                if (self.reaches(ref.*, slot)) {
                    return self.fail(slot, .define_cycle, "defining this slot would create a dependency cycle");
                }
            }
        }

        const cloned = try value.clone(self.allocator);
        self.revision += 1;
        const target = if (origin == .user) &self.overrides else &self.values;
        if (target.fetchRemove(slot)) |kv| {
            var old = kv.value;
            old.deinit(self.allocator);
        }
        try target.put(slot, cloned);

        try self.setDeps(slot, refs);
        var changed = std.AutoHashMap(u32, void).init(self.allocator);
        try self.withDependents(slot, &changed);
        return .{ .ok = true, .changed = changed };
    }

    /// User override: atomic substitution of a slot's value. Pass
    /// `null` to clear the override.
    pub fn override(self: *SlotTable, slot: u32, value: ?SlotValue) !DefineResult {
        if (value == null) {
            self.revision += 1;
            if (self.overrides.fetchRemove(slot)) |kv| {
                var old = kv.value;
                old.deinit(self.allocator);
            }
            var empty_refs = std.AutoHashMap(u32, void).init(self.allocator);
            defer empty_refs.deinit();
            try self.setDeps(slot, empty_refs);
            var changed = std.AutoHashMap(u32, void).init(self.allocator);
            try self.withDependents(slot, &changed);
            return .{ .ok = true, .changed = changed };
        }
        return self.define(slot, value.?, .user);
    }

    /// Viewer-side raw cell write (input cells, preference cells). No
    /// validation — the value is stored as an opaque `.cell` object.
    /// `value` is cloned; caller retains ownership of the input. Returns
    /// the changed-slot set (caller owns; deinit()).
    pub fn setCell(self: *SlotTable, slot: u32, value: expr_mod.RawObject) !std.AutoHashMap(u32, void) {
        const cloned = try value.clone(self.allocator);
        // Input cells change on every pointer move. That matters only to an
        // expression that reads the cell.
        const shown = if (self.values.get(slot)) |old| old != .cell or old.cell != .raw else false;
        if (shown or self.dependents.contains(slot)) self.revision += 1;
        if (self.values.fetchRemove(slot)) |kv| {
            var old = kv.value;
            old.deinit(self.allocator);
        }
        try self.values.put(slot, .{ .cell = .{ .raw = cloned } });
        var changed = std.AutoHashMap(u32, void).init(self.allocator);
        try self.withDependents(slot, &changed);
        return changed;
    }

    /// Populate standard theme tokens (viewer origin). `theme` entries
    /// are (slot, CellValue) pairs; the table wraps each as `.cell` and
    /// clones it. Returns the changed-slot set (caller owns).
    pub fn applyTheme(self: *SlotTable, theme: []const ThemeEntry) !std.AutoHashMap(u32, void) {
        var changed = std.AutoHashMap(u32, void).init(self.allocator);
        for (theme) |entry| {
            var result = try self.define(entry.slot, .{ .cell = entry.value }, .viewer);
            if (result.ok) {
                var it = result.changed.keyIterator();
                while (it.next()) |s| try changed.put(s.*, {});
            }
            result.changed.deinit();
        }
        // Theme swap invalidates the last-good cache: stale values from
        // the previous theme must not shadow the new resolution.
        var lgit = self.last_good.iterator();
        while (lgit.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.* == .string) self.allocator.free(entry.value_ptr.string);
        }
        self.last_good.clearRetainingCapacity();
        return changed;
    }

    // ── Reads ─────────────────────────────────────────────────────────

    /// The effective (post-override) stored value, if any.
    pub fn get(self: *const SlotTable, slot: u32) ?*const SlotValue {
        if (self.overrides.getPtr(slot)) |v| return v;
        if (self.values.getPtr(slot)) |v| return v;
        return null;
    }

    pub fn has(self: *const SlotTable, slot: u32) bool {
        return self.overrides.contains(slot) or self.values.contains(slot);
    }

    /// Distinct slots currently held (values ∪ overrides) — the
    /// authoritative slot count for `ViewerMetrics.slot_count`.
    pub fn count(self: *const SlotTable) u32 {
        var overlap: u32 = 0;
        var it = self.overrides.keyIterator();
        while (it.next()) |k| {
            if (self.values.contains(k.*)) overlap += 1;
        }
        return @intCast(self.values.count() + self.overrides.count() - overlap);
    }

    /// Resolve a slot to its renderable value in a node's state context.
    /// Non-`.cell` slot values (style/schema/…) pass through as `.legacy`,
    /// unresolved — mirroring the TS reference's `stored.kind !== 'cell'`
    /// branch. `arena` backs any owned strings the resolution produces
    /// (formatted colors, concat/format-num results, cache keys) — pass a
    /// scope the caller controls (e.g. a per-frame arena); results
    /// referencing `.string` are valid exactly as long as the arena is.
    pub fn resolve(self: *SlotTable, arena: Allocator, slot: u32, active_states: StateSet) !Resolved {
        const states = try effectiveStates(arena, active_states);

        const stored = self.get(slot) orelse return .none;
        if (stored.* != .cell) return .{ .legacy = stored };
        if (stored.cell == .raw) return .{ .raw = &stored.cell.raw };

        const key = try cacheKey(arena, slot, states);
        var in_flight = std.AutoHashMap(u32, void).init(arena);
        const result = try self.resolveCellValue(arena, &stored.cell, states, &in_flight);

        if (result == .invalid) {
            if (self.last_good.get(key)) |v| return exprToResolved(v);
            return .none;
        }
        var buf: [16]u8 = undefined;
        const renderable = expr_mod.toRenderable(result, &buf);
        switch (renderable) {
            .none => return .none,
            .number => |n| {
                try self.rememberLastGood(key, .{ .number = n });
                return .{ .number = n };
            },
            .boolean => |b| {
                try self.rememberLastGood(key, .{ .boolean = b });
                return .{ .boolean = b };
            },
            .string => |s| {
                const owned = try arena.dupe(u8, s);
                try self.rememberLastGood(key, .{ .string = try self.allocator.dupe(u8, s) });
                return .{ .string = owned };
            },
        }
    }

    /// Resolve a node prop that may be a slot reference: numbers are slot
    /// refs, everything else is a literal (returned as-is via `literal`).
    pub fn resolveProp(self: *SlotTable, arena: Allocator, prop_is_slot_ref: bool, slot_or_literal: CellValue, active_states: StateSet) !Resolved {
        if (prop_is_slot_ref and slot_or_literal == .number) {
            const slot: u32 = @intFromFloat(slot_or_literal.number);
            return self.resolve(arena, slot, active_states);
        }
        return switch (slot_or_literal) {
            .number => |n| .{ .number = n },
            .string => |s| .{ .string = s },
            .boolean => |b| .{ .boolean = b },
            else => .none,
        };
    }

    /// All referenced-by edges for a slot (introspection/provenance).
    /// Caller does not own the returned set.
    pub fn dependentsOf(self: *const SlotTable, slot: u32) ?*const std.AutoHashMap(u32, void) {
        return self.dependents.getPtr(slot);
    }

    // ── Internals ─────────────────────────────────────────────────────

    /// Remember a slot's last-good scalar. `value.string`, if present,
    /// must already be an owned dupe (using `self.allocator`) — callers
    /// pass table-owned storage so the cache and the table share one
    /// free.
    fn rememberLastGood(self: *SlotTable, key: []const u8, value: ExprValue) !void {
        if (self.last_good.fetchRemove(key)) |kv| {
            self.allocator.free(kv.key);
            if (kv.value == .string) self.allocator.free(kv.value.string);
        }
        const owned_key = try self.allocator.dupe(u8, key);
        try self.last_good.put(owned_key, value);
    }

    fn resolveCellValue(
        self: *SlotTable,
        arena: Allocator,
        value: *const CellValue,
        states: []const []const u8,
        in_flight: *std.AutoHashMap(u32, void),
    ) !ExprValue {
        switch (value.*) {
            .compound => |c| {
                for (c.entries) |entry| {
                    if (std.mem.eql(u8, entry.state, slots_mod.STATE_DEFAULT)) continue;
                    if (containsStr(states, entry.state)) {
                        return self.resolveCellValue(arena, &entry.value, states, in_flight);
                    }
                }
                for (c.entries) |entry| {
                    if (std.mem.eql(u8, entry.state, slots_mod.STATE_DEFAULT)) {
                        return self.resolveCellValue(arena, &entry.value, states, in_flight);
                    }
                }
                return .invalid;
            },
            .expr => {
                const Ctx = struct {
                    table: *SlotTable,
                    arena: Allocator,
                    states: []const []const u8,
                    in_flight: *std.AutoHashMap(u32, void),
                    err: ?anyerror = null,

                    fn resolveRef(ptr: *anyopaque, slot: u32) ExprValue {
                        const self_ctx: *@This() = @ptrCast(@alignCast(ptr));
                        if (self_ctx.in_flight.contains(slot)) return .invalid;
                        self_ctx.in_flight.put(slot, {}) catch {
                            self_ctx.err = error.OutOfMemory;
                            return .invalid;
                        };
                        defer _ = self_ctx.in_flight.remove(slot);

                        const stored = self_ctx.table.get(slot) orelse return .invalid;
                        if (stored.* != .cell or stored.cell == .raw) return .invalid;
                        return self_ctx.table.resolveCellValue(self_ctx.arena, &stored.cell, self_ctx.states, self_ctx.in_flight) catch |e| {
                            self_ctx.err = e;
                            return .invalid;
                        };
                    }
                };
                var ctx_state = Ctx{ .table = self, .arena = arena, .states = states, .in_flight = in_flight };
                const eval_ctx = EvalContext{
                    .contrast_algorithm = self.contrast_algorithm,
                    .resolveRefFn = Ctx.resolveRef,
                    .resolve_ctx = &ctx_state,
                    .string_arena = arena,
                };
                const result = expr_mod.evaluateExpr(value, eval_ctx);
                if (ctx_state.err) |e| return e;
                return result;
            },
            .number => |n| return .{ .number = n },
            .string => |s| return .{ .string = s },
            .boolean => |b| return .{ .boolean = b },
            .raw => return .invalid,
        }
    }

    /// Is `to` reachable from `from` following dependency edges?
    fn reaches(self: *const SlotTable, from: u32, to: u32) bool {
        var seen = std.AutoHashMap(u32, void).init(self.allocator);
        defer seen.deinit();
        return self.reachesInner(from, to, &seen);
    }

    fn reachesInner(self: *const SlotTable, from: u32, to: u32, seen: *std.AutoHashMap(u32, void)) bool {
        if (from == to) return true;
        if (seen.contains(from)) return false;
        seen.put(from, {}) catch return false;
        if (self.deps.getPtr(from)) |set| {
            var it = set.keyIterator();
            while (it.next()) |next| {
                if (self.reachesInner(next.*, to, seen)) return true;
            }
        }
        return false;
    }

    fn setDeps(self: *SlotTable, slot: u32, refs: std.AutoHashMap(u32, void)) !void {
        if (self.deps.getPtr(slot)) |old_set| {
            var it = old_set.keyIterator();
            while (it.next()) |old_ref| {
                if (self.dependents.getPtr(old_ref.*)) |dep_set| {
                    _ = dep_set.remove(slot);
                }
            }
            old_set.deinit();
        }
        var owned = std.AutoHashMap(u32, void).init(self.allocator);
        var rit = refs.keyIterator();
        while (rit.next()) |r| try owned.put(r.*, {});
        try self.deps.put(slot, owned);

        rit = refs.keyIterator();
        while (rit.next()) |ref| {
            const gop = try self.dependents.getOrPut(ref.*);
            if (!gop.found_existing) gop.value_ptr.* = std.AutoHashMap(u32, void).init(self.allocator);
            try gop.value_ptr.put(slot, {});
        }
    }

    /// slot + all transitive dependents, added to `out`.
    fn withDependents(self: *SlotTable, slot: u32, out: *std.AutoHashMap(u32, void)) !void {
        if (out.contains(slot)) return;
        try out.put(slot, {});
        if (self.dependents.getPtr(slot)) |set| {
            var it = set.keyIterator();
            while (it.next()) |dep| try self.withDependents(dep.*, out);
        }
    }

    fn fail(self: *SlotTable, slot: u32, code: SlotErrorCode, message: []const u8) DefineResult {
        return .{ .ok = false, .err = .{ .code = code, .message = message, .slot = slot }, .changed = std.AutoHashMap(u32, void).init(self.allocator) };
    }
};

/// A (slot, CellValue) pair for bulk theme application. Value is
/// borrowed for the duration of the applyTheme() call (the table clones).
pub const ThemeEntry = struct {
    slot: u32,
    value: CellValue,
};

fn containsStr(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |h| {
        if (std.mem.eql(u8, h, needle)) return true;
    }
    return false;
}

fn exprToResolved(v: ExprValue) Resolved {
    return switch (v) {
        .number => |n| .{ .number = n },
        .string => |s| .{ .string = s },
        .boolean => |b| .{ .boolean = b },
        else => .none,
    };
}

/// Apply the disabled-suppression rule to a state set (allocates the
/// filtered copy in `arena`; a no-op borrow when 'disabled' is absent).
fn effectiveStates(arena: Allocator, states: StateSet) ![]const []const u8 {
    if (!containsStr(states, "disabled")) return states;
    var out: std.ArrayList([]const u8) = .empty;
    for (states) |s| {
        if (!slots_mod.isSuppressedByDisabled(s)) try out.append(arena, s);
    }
    return out.toOwnedSlice(arena);
}

fn cacheKey(arena: Allocator, slot: u32, states: []const []const u8) ![]const u8 {
    if (states.len == 0) return std.fmt.allocPrint(arena, "{d}", .{slot});
    const sorted = try arena.dupe([]const u8, states);
    std.mem.sort([]const u8, sorted, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{d}", .{slot});
    for (sorted) |s| {
        try out.append(arena, '|');
        try out.appendSlice(arena, s);
    }
    return out.toOwnedSlice(arena);
}

// ── Built-in standard themes ─────────────────────────────────────────

const TokenSlot = slots_mod.TokenSlot;

fn colorLit(allocator: Allocator, hex: []const u8) !CellValue {
    return .{ .string = try allocator.dupe(u8, hex) };
}

fn refArg(allocator: Allocator, slot: u32) ![]CellValue {
    const args = try allocator.alloc(CellValue, 1);
    args[0] = .{ .number = @floatFromInt(slot) };
    return args;
}

/// Builds the standard derived cells (text-on-accent, focus-ring) and
/// theme token literals for one of the two built-in themes. Caller owns
/// the returned entries (and their CellValues) and must free with
/// `freeThemeEntries` after passing to applyTheme (which clones).
pub fn buildTheme(allocator: Allocator, dark: bool) ![]ThemeEntry {
    const Hex = struct { slot: TokenSlot, light: []const u8, dark: []const u8 };
    const table = [_]Hex{
        .{ .slot = .surface, .light = "#fafafa", .dark = "#1a1a22" },
        .{ .slot = .surface_raised, .light = "#ffffff", .dark = "#26262f" },
        .{ .slot = .text_primary, .light = "#1a1a1e", .dark = "#ececf1" },
        .{ .slot = .text_secondary, .light = "#5c5c66", .dark = "#a3a3b0" },
        .{ .slot = .border, .light = "#d4d4dc", .dark = "#3d3d4a" },
        .{ .slot = .accent, .light = "#3355cc", .dark = "#7a9aff" },
        .{ .slot = .error_token, .light = "#b3261e", .dark = "#ff7a70" },
        .{ .slot = .warning, .light = "#9a6a00", .dark = "#e0aa30" },
        .{ .slot = .success, .light = "#1e7d3c", .dark = "#5fd080" },
        .{ .slot = .info, .light = "#20658f", .dark = "#66b5e8" },
    };

    var entries: std.ArrayList(ThemeEntry) = .empty;
    for (table) |row| {
        const hex = if (dark) row.dark else row.light;
        try entries.append(allocator, .{ .slot = @intFromEnum(row.slot), .value = try colorLit(allocator, hex) });
    }

    // text-on-accent: ['contrast-text', ['ref', ACCENT], '#ffffff', '#000000']
    {
        const args = try allocator.alloc(CellValue, 3);
        args[0] = .{ .expr = .{ .op = try allocator.dupe(u8, "ref"), .args = try refArg(allocator, @intFromEnum(TokenSlot.accent)) } };
        args[1] = try colorLit(allocator, "#ffffff");
        args[2] = try colorLit(allocator, "#000000");
        const value = CellValue{ .expr = .{ .op = try allocator.dupe(u8, "contrast-text"), .args = args } };
        try entries.append(allocator, .{ .slot = @intFromEnum(TokenSlot.text_on_accent), .value = value });
    }
    // focus-ring: ['set-alpha', ['ref', ACCENT], 0.85]
    {
        const args = try allocator.alloc(CellValue, 2);
        args[0] = .{ .expr = .{ .op = try allocator.dupe(u8, "ref"), .args = try refArg(allocator, @intFromEnum(TokenSlot.accent)) } };
        args[1] = .{ .number = 0.85 };
        const value = CellValue{ .expr = .{ .op = try allocator.dupe(u8, "set-alpha"), .args = args } };
        try entries.append(allocator, .{ .slot = @intFromEnum(TokenSlot.focus_ring), .value = value });
    }

    return entries.toOwnedSlice(allocator);
}

pub fn freeThemeEntries(allocator: Allocator, entries: []ThemeEntry) void {
    for (entries) |*e| e.value.deinit(allocator);
    allocator.free(entries);
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;

test "define + resolve a literal app slot" {
    var table = SlotTable.init(testing.allocator);
    defer table.deinit();

    var result = try table.define(256, .{ .cell = .{ .number = 42 } }, .app);
    result.changed.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const resolved = try table.resolve(arena.allocator(), 256, &.{});
    try testing.expectEqual(@as(f64, 42), resolved.number);
}

test "app cannot define a reserved slot" {
    var table = SlotTable.init(testing.allocator);
    defer table.deinit();

    var result = try table.define(5, .{ .cell = .{ .number = 1 } }, .app);
    defer result.changed.deinit();
    try testing.expect(!result.ok);
    try testing.expectEqual(SlotErrorCode.slot_reserved, result.err.?.code);
}

test "self-referencing expression is a cycle" {
    var table = SlotTable.init(testing.allocator);
    defer table.deinit();

    const args = try testing.allocator.alloc(CellValue, 1);
    args[0] = .{ .number = 256 };
    var value = CellValue{ .expr = .{ .op = try testing.allocator.dupe(u8, "ref"), .args = args } };
    defer value.deinit(testing.allocator);

    var result = try table.define(256, .{ .cell = value }, .app);
    defer result.changed.deinit();
    try testing.expect(!result.ok);
    try testing.expectEqual(SlotErrorCode.define_cycle, result.err.?.code);
}

test "indirect cycle through two slots is rejected" {
    var table = SlotTable.init(testing.allocator);
    defer table.deinit();

    // 257 = ref(256)
    {
        const args = try testing.allocator.alloc(CellValue, 1);
        args[0] = .{ .number = 256 };
        var v = CellValue{ .expr = .{ .op = try testing.allocator.dupe(u8, "ref"), .args = args } };
        defer v.deinit(testing.allocator);
        var result = try table.define(257, .{ .cell = v }, .app);
        result.changed.deinit();
    }
    // 256 = ref(257) would close the cycle
    const args = try testing.allocator.alloc(CellValue, 1);
    args[0] = .{ .number = 257 };
    var v2 = CellValue{ .expr = .{ .op = try testing.allocator.dupe(u8, "ref"), .args = args } };
    defer v2.deinit(testing.allocator);
    var result2 = try table.define(256, .{ .cell = v2 }, .app);
    defer result2.changed.deinit();
    try testing.expect(!result2.ok);
    try testing.expectEqual(SlotErrorCode.define_cycle, result2.err.?.code);
}

test "expression cell resolves through a ref" {
    var table = SlotTable.init(testing.allocator);
    defer table.deinit();

    {
        var result = try table.define(300, .{ .cell = .{ .number = 10 } }, .app);
        result.changed.deinit();
    }
    const args = try testing.allocator.alloc(CellValue, 2);
    args[0] = .{ .expr = .{ .op = try testing.allocator.dupe(u8, "ref"), .args = try refArg(testing.allocator, 300) } };
    args[1] = .{ .number = 5 };
    var value = CellValue{ .expr = .{ .op = try testing.allocator.dupe(u8, "add"), .args = args } };
    defer value.deinit(testing.allocator);
    {
        var result = try table.define(301, .{ .cell = value }, .app);
        result.changed.deinit();
    }

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const resolved = try table.resolve(arena.allocator(), 301, &.{});
    try testing.expectEqual(@as(f64, 15), resolved.number);
}

test "redefining a dependency marks the dependent slot changed" {
    var table = SlotTable.init(testing.allocator);
    defer table.deinit();
    {
        var result = try table.define(400, .{ .cell = .{ .number = 1 } }, .app);
        result.changed.deinit();
    }
    const args = try testing.allocator.alloc(CellValue, 1);
    args[0] = .{ .expr = .{ .op = try testing.allocator.dupe(u8, "ref"), .args = try refArg(testing.allocator, 400) } };
    var value = CellValue{ .expr = .{ .op = try testing.allocator.dupe(u8, "neg"), .args = args } };
    defer value.deinit(testing.allocator);
    {
        var result = try table.define(401, .{ .cell = value }, .app);
        result.changed.deinit();
    }

    var result = try table.define(400, .{ .cell = .{ .number = 2 } }, .app);
    defer result.changed.deinit();
    try testing.expect(result.changed.contains(400));
    try testing.expect(result.changed.contains(401));
}

test "compound value resolves by active state, falling back to default" {
    var table = SlotTable.init(testing.allocator);
    defer table.deinit();

    const entries = try testing.allocator.alloc(expr_mod.CompoundEntry, 2);
    entries[0] = .{ .state = try testing.allocator.dupe(u8, "hover"), .value = .{ .string = try testing.allocator.dupe(u8, "#ff0000") } };
    entries[1] = .{ .state = try testing.allocator.dupe(u8, "default"), .value = .{ .string = try testing.allocator.dupe(u8, "#00ff00") } };
    var value = CellValue{ .compound = .{ .entries = entries } };
    defer value.deinit(testing.allocator);
    {
        var result = try table.define(256, .{ .cell = value }, .app);
        result.changed.deinit();
    }

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const hovered = try table.resolve(arena.allocator(), 256, &.{"hover"});
    try testing.expectEqualStrings("#ff0000", hovered.string);

    const default = try table.resolve(arena.allocator(), 256, &.{});
    try testing.expectEqualStrings("#00ff00", default.string);
}

test "disabled suppresses hover in state resolution" {
    var table = SlotTable.init(testing.allocator);
    defer table.deinit();

    const entries = try testing.allocator.alloc(expr_mod.CompoundEntry, 2);
    entries[0] = .{ .state = try testing.allocator.dupe(u8, "hover"), .value = .{ .string = try testing.allocator.dupe(u8, "#ff0000") } };
    entries[1] = .{ .state = try testing.allocator.dupe(u8, "default"), .value = .{ .string = try testing.allocator.dupe(u8, "#00ff00") } };
    var value = CellValue{ .compound = .{ .entries = entries } };
    defer value.deinit(testing.allocator);
    {
        var result = try table.define(256, .{ .cell = value }, .app);
        result.changed.deinit();
    }

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const resolved = try table.resolve(arena.allocator(), 256, &.{ "hover", "disabled" });
    try testing.expectEqualStrings("#00ff00", resolved.string);
}

test "invalid expression falls back to last-good value" {
    var table = SlotTable.init(testing.allocator);
    defer table.deinit();

    {
        var result = try table.define(256, .{ .cell = .{ .number = 10 } }, .app);
        result.changed.deinit();
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    _ = try table.resolve(arena.allocator(), 256, &.{}); // seed last-good = 10

    // Redefine with an expression that evaluates INVALID (division by zero).
    const args = try testing.allocator.alloc(CellValue, 2);
    args[0] = .{ .number = 1 };
    args[1] = .{ .number = 0 };
    var value = CellValue{ .expr = .{ .op = try testing.allocator.dupe(u8, "div"), .args = args } };
    defer value.deinit(testing.allocator);
    {
        var result = try table.define(256, .{ .cell = value }, .viewer);
        result.changed.deinit();
    }

    const resolved = try table.resolve(arena.allocator(), 256, &.{});
    try testing.expectEqual(@as(f64, 10), resolved.number);
}

test "user override is atomic and clearable" {
    var table = SlotTable.init(testing.allocator);
    defer table.deinit();
    {
        var result = try table.define(256, .{ .cell = .{ .number = 1 } }, .app);
        result.changed.deinit();
    }
    {
        var result = try table.override(256, .{ .cell = .{ .number = 99 } });
        result.changed.deinit();
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    {
        const resolved = try table.resolve(arena.allocator(), 256, &.{});
        try testing.expectEqual(@as(f64, 99), resolved.number);
    }
    {
        var result = try table.override(256, null);
        result.changed.deinit();
    }
    {
        const resolved = try table.resolve(arena.allocator(), 256, &.{});
        try testing.expectEqual(@as(f64, 1), resolved.number);
    }
}

test "setCell stores a raw opaque object and resolve returns it" {
    var table = SlotTable.init(testing.allocator);
    defer table.deinit();

    const fields = try testing.allocator.alloc(expr_mod.RawField, 1);
    fields[0] = .{ .key = try testing.allocator.dupe(u8, "x"), .value = .{ .number = 7 } };
    const raw = expr_mod.RawObject{ .fields = fields };
    defer raw.deinit(testing.allocator);

    var changed = try table.setCell(131, raw);
    defer changed.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const resolved = try table.resolve(arena.allocator(), 131, &.{});
    try testing.expect(resolved == .raw);
    try testing.expectEqual(@as(f64, 7), resolved.raw.get("x").?.number);
}

test "applyTheme populates standard tokens and derived cells" {
    var table = SlotTable.init(testing.allocator);
    defer table.deinit();

    const entries = try buildTheme(testing.allocator, false);
    defer freeThemeEntries(testing.allocator, entries);
    var changed = try table.applyTheme(entries);
    defer changed.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const surface = try table.resolve(arena.allocator(), @intFromEnum(TokenSlot.surface), &.{});
    try testing.expectEqualStrings("#fafafa", surface.string);

    const text_on_accent = try table.resolve(arena.allocator(), @intFromEnum(TokenSlot.text_on_accent), &.{});
    try testing.expect(text_on_accent == .string);
}

test "overriding accent propagates to derived focus-ring" {
    var table = SlotTable.init(testing.allocator);
    defer table.deinit();

    const entries = try buildTheme(testing.allocator, false);
    defer freeThemeEntries(testing.allocator, entries);
    var changed = try table.applyTheme(entries);
    changed.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const before = try table.resolve(arena.allocator(), @intFromEnum(TokenSlot.focus_ring), &.{});

    const green = try testing.allocator.dupe(u8, "#00ff00");
    defer testing.allocator.free(green);
    var result = try table.override(@intFromEnum(TokenSlot.accent), .{ .cell = .{ .string = green } });
    defer result.changed.deinit();
    try testing.expect(result.changed.contains(@intFromEnum(TokenSlot.focus_ring)));

    const after = try table.resolve(arena.allocator(), @intFromEnum(TokenSlot.focus_ring), &.{});
    try testing.expect(!std.mem.eql(u8, before.string, after.string));
}
