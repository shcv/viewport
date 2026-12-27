// source.zig — Source-side local state management for the Viewport protocol.
//
// This mirrors the TypeScript SourceState (../../../src/source/state.ts) —
// pending state accumulates app mutations (coalesced where the coalescing
// rules below say it's safe), flush() bundles pending ops into protocol
// messages, and a commit step advances published state and clears pending
// once the caller confirms the messages were actually sent.
//
// This is a from-scratch implementation of the *intended* semantics, not a
// port of the TypeScript file: the TS SourceState has several confirmed bugs
// (catalogued in ../../../specs/roadmap.md §4, "SourceState" bullets) that
// this implementation deliberately does not reproduce. See "Deviations from
// the TypeScript reference" below for the specific list and how each is
// handled here.
//
// ── Ownership model ────────────────────────────────────────────────
//
// Pending and published state each own an arena allocator. Every VNode /
// PatchOp / SlotValue / Field / CellSubscription handed to this
// module by the caller is deep-copied into the relevant arena before being
// stored — the caller's original data can be freed or mutated immediately
// after the call returns, and later app-side mutation of what was passed in
// can never retroactively change what flush() emits. This matches
// slot_table.zig's existing "the table deep-clones what it stores" precedent
// (see its top-of-file comment) rather than the render-tree convention of
// borrowing string/slice data.
//
// ── Flush / commit two-step ────────────────────────────────────────
//
// flush() builds and returns `[]ProtocolMessage` referencing data still
// owned by the *pending* arena — it does NOT clear pending or advance
// published state. The caller sends the messages; only after the send
// succeeds does it call commit(), which copies the flushed tree/slots/
// schemas into the published arena, bumps seq, and resets the pending
// arena for the next window. If the send fails, the caller simply doesn't
// call commit() — pending is untouched and a later flush() reproduces the
// same messages (patches/data rows included), so nothing is lost.
//
// discard() is provided for the caller that wants to abandon a flush
// without retrying (rare, but explicit rather than silently leaking pending
// state forever).
//
// ── Deviations from the TypeScript reference ───────────────────────
//
// - Patch-after-setTree in the same pending window is preserved: setTree()
//   clears only patches queued *before* it; patch() calls after setTree()
//   append normally and flush() emits TREE then PATCH. (TS bug: none here —
//   TS already gets this right per its doc comment, and this Zig port keeps
//   the same behavior. Included here for completeness against the roadmap
//   bullet list.)
// - Coalescing is per-target ordered, not a "collapse to last" map: pure
//   `set` ops merge into the most recent pending op for the *same target*
//   only when that prior op is itself a pure `set`; structural ops
//   (childrenInsert/Remove/Move, remove, replace) are appended in order and
//   never merged, and merging never reorders ops relative to other targets.
//   (Fixes the TS bug where a per-target coalescing map reorders ops across
//   targets on flush, and the bug where a pure-set patch after a structural
//   patch on the same target erases the structural op — see `patch()`.)
// - flush() does not destroy or mutate pending state before the caller
//   confirms the send succeeded — see the two-step above. (Fixes the TS bug
//   where flush() commits published state and destroys pending before the
//   transport sends, with no error path.)
// - Rows are encoded when they are added, by the schema of that moment. A new
//   schema for a slot starts it again without rows, here and in the viewer, so
//   no row is ever read by another schema than its own.
// - One coherent seq: a single `u64` on SourceState, incremented exactly
//   once per successful commit(), and it's what the caller is expected to
//   stamp on the outgoing frame header's `seq` field (this module doesn't
//   touch wire encoding, but documents the contract here so the caller
//   doesn't have to guess). (Fixes the TS bug where three unrelated seq
//   counters exist and `published.seq` never reaches the wire.)
// - Pending/published own their data via deep-copy into arenas (see above).
//   (Fixes the TS bug where pending/published hold app objects by
//   reference, so a later app mutation silently changes what flushes.)
//
// ── Time model ──────────────────────────────────────────────────────
//
// No timers here, matching the rest of this Zig port (see zig/CLAUDE.md's
// viewer-side "Time model" note): flush() is called explicitly by the
// caller whenever it decides to flush (immediately, on an interval, on
// idle, ...). Auto/idle/immediate flush *policy* is the caller's job, not
// SourceState's — this mirrors the TS reference's own split between
// `state.ts` (mechanism) and `flush.ts` (policy helpers built on top).

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const data = @import("../core/data.zig");

const VNode = types.VNode;
const NodeProps = types.NodeProps;
const props_mod = @import("../core/props.zig");
const PatchOp = types.PatchOp;
const SlotValue = types.SlotValue;
const ProtocolMessage = types.ProtocolMessage;
const CellSubscription = types.CellSubscription;

// ── Deep-clone helpers ──────────────────────────────────────────────
//
// These clone into a caller-supplied arena. Nothing here ever frees
// individual fields — the arena is reset (or destroyed) as a whole, the
// same pattern paint.zig / slot_table.zig already use for scratch/owned
// allocations respectively.

fn cloneString(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    return arena.dupe(u8, s);
}

fn cloneOptString(arena: Allocator, s: ?[]const u8) Allocator.Error!?[]const u8 {
    if (s) |v| return try cloneString(arena, v);
    return null;
}

fn cloneStringSlice(arena: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, items.len);
    for (items, 0..) |s, i| out[i] = try cloneString(arena, s);
    return out;
}

fn cloneColor(arena: Allocator, color: ?types.ColorRef) Allocator.Error!?types.ColorRef {
    return switch (color orelse return null) {
        .literal => |c| .{ .literal = try cloneString(arena, c) },
        .slot => |s| .{ .slot = s },
    };
}

fn cloneTextRuns(arena: Allocator, runs: []const types.TextRun) Allocator.Error![]const types.TextRun {
    const out = try arena.alloc(types.TextRun, runs.len);
    for (runs, 0..) |r, i| {
        out[i] = .{
            .text = try cloneString(arena, r.text),
            .color = try cloneColor(arena, r.color),
            .weight = r.weight,
            .italic = r.italic,
            .decoration = r.decoration,
        };
    }
    return out;
}

fn cloneNodeProps(arena: Allocator, props: NodeProps) Allocator.Error!NodeProps {
    return props_mod.clone(arena, props);
}

/// Deep-clone a VNode tree into `arena`. Recursive — depth is bounded by
/// whatever the app's tree depth is, same as tree.zig's `vnodeToRenderNode`.
fn cloneVNode(arena: Allocator, node: VNode) Allocator.Error!VNode {
    const children = try arena.alloc(VNode, node.children.len);
    for (node.children, 0..) |child, i| {
        children[i] = try cloneVNode(arena, child);
    }
    return .{
        .id = node.id,
        .node_type = node.node_type,
        .props = try cloneNodeProps(arena, node.props),
        .children = children,
    };
}

fn clonePatchOp(arena: Allocator, op: PatchOp) Allocator.Error!PatchOp {
    var out = op;
    if (op.set) |s| out.set = try cloneNodeProps(arena, s);
    if (op.children_insert) |ci| {
        out.children_insert = .{
            .index = ci.index,
            .node = try cloneVNode(arena, ci.node),
        };
    }
    if (op.replace) |r| out.replace = try cloneVNode(arena, r);
    return out;
}

fn cloneCellSubscription(arena: Allocator, sub: CellSubscription) Allocator.Error!CellSubscription {
    return .{
        .slot = sub.slot,
        .max_rate_hz = sub.max_rate_hz,
        .debounce_ms = sub.debounce_ms,
        .coalesce = sub.coalesce,
        .attach = try arena.dupe(u32, sub.attach),
    };
}

fn isPureSet(op: PatchOp) bool {
    return op.set != null and
        op.children_insert == null and
        op.children_remove == null and
        op.children_move == null and
        !op.remove and
        op.replace == null;
}

/// Merge `src` NodeProps fields into `dst` (last-write-wins per field,
/// matching the TS reference's `{ ...mergeable.set, ...op.set }` spread).
fn mergeNodeProps(dst: *NodeProps, src: NodeProps) void {
    inline for (std.meta.fields(NodeProps)) |f| {
        if (@field(src, f.name) != null) {
            @field(dst.*, f.name) = @field(src, f.name);
        }
    }
}

// ── Pending / published state ──────────────────────────────────────

// NOTE on hashmap flavor: these use *unmanaged* hashmaps (allocator passed
// explicitly at each call site) rather than std.AutoHashMap. The managed
// variant stores an `Allocator` value (a `{ptr, vtable}` pair) inside the
// map at `.init()` time; `ArenaAllocator.allocator()` returns an `Allocator`
// whose `ptr` is the arena's *current* address. Since `PendingState`/
// `PublishedState` are returned by value from `init()` and then stored into
// `SourceState` fields (a move), any `Allocator` captured before that move
// would point at a dead stack temporary — the exact segfault this caused
// during development. Unmanaged maps sidestep the whole problem: no
// `Allocator` value is ever stored, only passed in fresh at each `.put`.

const PendingState = struct {
    arena: std.heap.ArenaAllocator,
    tree: ?VNode = null,
    patches: std.ArrayList(PatchOp) = .empty,
    slots: std.AutoHashMapUnmanaged(u32, SlotValue) = .empty,
    schemas: std.AutoHashMapUnmanaged(u32, data.Schema) = .empty,
    /// The records of each slot, in the order that slots first had one.
    records: std.AutoArrayHashMapUnmanaged(u32, std.ArrayList([]const u8)) = .empty,
    subscriptions: std.AutoHashMapUnmanaged(u32, CellSubscription) = .empty,
    unsubscribes: std.AutoHashMapUnmanaged(u32, void) = .empty,
    dirty: bool = false,

    fn init(backing: Allocator) PendingState {
        return .{ .arena = std.heap.ArenaAllocator.init(backing) };
    }

    fn deinit(self: *PendingState) void {
        self.arena.deinit();
    }
};

const PublishedState = struct {
    arena: std.heap.ArenaAllocator,
    tree: ?VNode = null,
    slots: std.AutoHashMapUnmanaged(u32, SlotValue) = .empty,
    schemas: std.AutoHashMapUnmanaged(u32, data.Schema) = .empty,

    fn init(backing: Allocator) PublishedState {
        return .{ .arena = std.heap.ArenaAllocator.init(backing) };
    }

    fn deinit(self: *PublishedState) void {
        self.arena.deinit();
    }
};

/// Read-only snapshot of published state, valid until the next commit()
/// or reset() (it borrows from the published arena — copy out anything
/// that needs to outlive that).
pub const PublishedSnapshot = struct {
    tree: ?VNode,
    slots: *const std.AutoHashMapUnmanaged(u32, SlotValue),
    schemas: *const std.AutoHashMapUnmanaged(u32, data.Schema),
    seq: u64,
};

/// Read-only snapshot of pending state (for tests / introspection).
pub const PendingSnapshot = struct {
    tree: ?VNode,
    patches: []const PatchOp,
    dirty: bool,
};

// ── SourceState ──────────────────────────────────────────────────────

pub const SourceState = struct {
    backing_allocator: Allocator,
    pending: PendingState,
    published: PublishedState,
    seq: u64 = 0,

    pub fn init(allocator: Allocator) SourceState {
        return .{
            .backing_allocator = allocator,
            .pending = PendingState.init(allocator),
            .published = PublishedState.init(allocator),
        };
    }

    pub fn deinit(self: *SourceState) void {
        self.pending.deinit();
        self.published.deinit();
    }

    // ── Mutations (accumulate into pending) ────────────────────────

    /// Set the full tree. Patches queued *before* this call are obsoleted
    /// by the full tree and dropped; patches queued *after* it in the same
    /// pending window are preserved and flush() emits TREE then PATCH.
    pub fn setTree(self: *SourceState, root: VNode) Allocator.Error!void {
        const arena = self.pending.arena.allocator();
        self.pending.tree = try cloneVNode(arena, root);
        self.pending.patches.clearRetainingCapacity();
        self.pending.dirty = true;
    }

    /// Apply patch operations. A pure `set` op merges into the most recent
    /// pending op for the same target only when that prior op is itself a
    /// pure `set` (last-write-wins per property via field-level merge).
    /// Structural ops are appended in order and never merged; merging never
    /// reorders relative to other targets' ops.
    pub fn patch(self: *SourceState, ops: []const PatchOp) Allocator.Error!void {
        const arena = self.pending.arena.allocator();
        for (ops) |op| {
            var mergeable: ?*PatchOp = null;
            if (isPureSet(op)) {
                var i = self.pending.patches.items.len;
                while (i > 0) {
                    i -= 1;
                    if (self.pending.patches.items[i].target == op.target) {
                        mergeable = &self.pending.patches.items[i];
                        break;
                    }
                }
            }
            if (mergeable) |m| {
                if (isPureSet(m.*)) {
                    var merged_props = m.set.?;
                    mergeNodeProps(&merged_props, try cloneNodeProps(arena, op.set.?));
                    m.set = merged_props;
                    continue;
                }
            }
            try self.pending.patches.append(arena, try clonePatchOp(arena, op));
        }
        self.pending.dirty = true;
    }

    /// Define a slot (last-write-wins for the same slot ID within a window).
    pub fn defineSlot(self: *SourceState, slot: u32, value: SlotValue) Allocator.Error!void {
        const arena = self.pending.arena.allocator();
        const cloned = try value.clone(arena);
        try self.pending.slots.put(arena, slot, cloned);
        self.pending.dirty = true;
    }

    /// Say what the rows of a slot are like. A slot starts again without rows,
    /// so this is also how to replace them all.
    pub fn defineSchema(self: *SourceState, slot: u32, fields: []const data.Field, sort: ?data.Sort) !void {
        const arena = self.pending.arena.allocator();
        return self.useSchema(slot, try data.describe(arena, fields, sort, null));
    }

    /// The same with an Isoform schema of your own, such as one with messages
    /// inside.
    pub fn useSchema(self: *SourceState, slot: u32, schema: []const u8) !void {
        const arena = self.pending.arena.allocator();
        try self.pending.schemas.put(arena, slot, try .open(arena, schema));
        _ = self.pending.records.orderedRemove(slot);
        self.pending.dirty = true;
    }

    /// Add a row, with a value for each field.
    pub fn emitData(self: *SourceState, slot: u32, row: []const data.Value) !void {
        const schema = self.pending.schemas.getPtr(slot) orelse self.published.schemas.getPtr(slot) orelse return error.NoSchema;
        return self.keep(slot, try schema.record(self.pending.arena.allocator(), row));
    }

    /// Add a record that is in Isoform's tagged form already.
    pub fn emitRecord(self: *SourceState, slot: u32, record: []const u8) !void {
        return self.keep(slot, try self.pending.arena.allocator().dupe(u8, record));
    }

    fn keep(self: *SourceState, slot: u32, record: []const u8) !void {
        const arena = self.pending.arena.allocator();
        const to = try self.pending.records.getOrPut(arena, slot);
        if (!to.found_existing) to.value_ptr.* = .empty;
        try to.value_ptr.append(arena, record);
        self.pending.dirty = true;
    }

    /// Subscribe to viewer-owned cells (last-write-wins per slot; clears
    /// any pending unsubscribe for the same slot, mirroring the TS
    /// reference).
    pub fn subscribe(self: *SourceState, subs: []const CellSubscription) Allocator.Error!void {
        const arena = self.pending.arena.allocator();
        for (subs) |sub| {
            const cloned = try cloneCellSubscription(arena, sub);
            try self.pending.subscriptions.put(arena, sub.slot, cloned);
            _ = self.pending.unsubscribes.remove(sub.slot);
        }
        self.pending.dirty = true;
    }

    /// Unsubscribe from viewer-owned cells (clears any pending subscribe
    /// for the same slot).
    pub fn unsubscribe(self: *SourceState, slots: []const u32) Allocator.Error!void {
        const arena = self.pending.arena.allocator();
        for (slots) |slot| {
            try self.pending.unsubscribes.put(arena, slot, {});
            _ = self.pending.subscriptions.remove(slot);
        }
        self.pending.dirty = true;
    }

    // ── Flush / commit ──────────────────────────────────────────────

    /// Build protocol messages from pending state. Does NOT clear pending
    /// or advance published state — call commit() after the caller has
    /// confirmed the returned messages were sent successfully. The
    /// messages reference data owned by the pending arena, so they stay
    /// valid until the next setTree/patch/.../commit/discard call (any of
    /// which may reset or extend that arena's contents).
    ///
    /// Returns an empty slice if nothing is pending. `messages` is
    /// allocated with `allocator` (caller-owned, distinct from the pending
    /// arena) since its lifetime is the caller's to manage.
    pub fn flush(self: *SourceState, allocator: Allocator) Allocator.Error![]ProtocolMessage {
        if (!self.pending.dirty) return &.{};

        var messages: std.ArrayList(ProtocolMessage) = .empty;
        errdefer messages.deinit(allocator);

        // Slot definitions first (viewer may need them before tree/patches).
        var slot_iter = self.pending.slots.iterator();
        while (slot_iter.next()) |entry| {
            try messages.append(allocator, .{ .define = .{ .slot = entry.key_ptr.*, .value = entry.value_ptr.* } });
        }

        // Schema definitions.
        var schema_iter = self.pending.schemas.iterator();
        while (schema_iter.next()) |entry| {
            try messages.append(allocator, .{ .schema = .{ .slot = entry.key_ptr.*, .schema = entry.value_ptr.artifact } });
        }

        // Subscriptions (before tree: input on the first frame must not
        // race an unsent subscription).
        if (self.pending.subscriptions.count() > 0 or self.pending.unsubscribes.count() > 0) {
            const arena = self.pending.arena.allocator();
            const subs = try arena.alloc(CellSubscription, self.pending.subscriptions.count());
            var i: usize = 0;
            var sub_iter = self.pending.subscriptions.valueIterator();
            while (sub_iter.next()) |v| {
                subs[i] = v.*;
                i += 1;
            }
            const unsubs = try arena.alloc(u32, self.pending.unsubscribes.count());
            i = 0;
            var un_iter = self.pending.unsubscribes.keyIterator();
            while (un_iter.next()) |k| {
                unsubs[i] = k.*;
                i += 1;
            }
            try messages.append(allocator, .{ .subscribe = .{ .subscriptions = subs, .unsubscribe = unsubs } });
        }

        // Full tree, then any patches queued after it in this window.
        if (self.pending.tree) |tree| {
            try messages.append(allocator, .{ .tree = .{ .root = tree } });
        }
        if (self.pending.patches.items.len > 0) {
            try messages.append(allocator, .{ .patch = .{ .ops = self.pending.patches.items } });
        }

        // The rows of each slot go together.
        for (self.pending.records.keys(), self.pending.records.values()) |slot, records| {
            try messages.append(allocator, .{ .data = .{ .schema = slot, .records = records.items } });
        }

        return try messages.toOwnedSlice(allocator);
    }

    /// Confirm the last flush() was sent successfully: advance published
    /// state to reflect pending, bump seq, and reset pending for the next
    /// window. Safe to call even if flush() returned an empty slice (it's
    /// a no-op in that case, since pending.dirty would already be false —
    /// but calling it unconditionally after a successful send is fine).
    pub fn commit(self: *SourceState) !void {
        if (!self.pending.dirty) return;

        const parena = self.published.arena.allocator();

        if (self.pending.tree) |tree| {
            self.published.tree = try cloneVNode(parena, tree);
        }
        var slot_iter = self.pending.slots.iterator();
        while (slot_iter.next()) |entry| {
            const cloned = try entry.value_ptr.clone(parena);
            try self.published.slots.put(parena, entry.key_ptr.*, cloned);
        }
        var schema_iter = self.pending.schemas.iterator();
        while (schema_iter.next()) |entry| {
            const cloned: data.Schema = try .open(parena, entry.value_ptr.artifact);
            try self.published.schemas.put(parena, entry.key_ptr.*, cloned);
        }

        self.seq += 1;
        self.resetPending();
    }

    /// Abandon the current pending window without publishing it (e.g. the
    /// caller decided not to retry after a failed send). Explicit rather
    /// than implicit so a discarded flush is never silently indistinguishable
    /// from a committed one in caller code.
    pub fn discard(self: *SourceState) void {
        self.resetPending();
    }

    fn resetPending(self: *SourceState) void {
        self.pending.deinit();
        self.pending = PendingState.init(self.backing_allocator);
    }

    // ── Introspection ────────────────────────────────────────────────

    pub fn hasPending(self: *const SourceState) bool {
        return self.pending.dirty;
    }

    pub fn getPendingSnapshot(self: *const SourceState) PendingSnapshot {
        return .{
            .tree = self.pending.tree,
            .patches = self.pending.patches.items,
            .dirty = self.pending.dirty,
        };
    }

    pub fn getPublished(self: *const SourceState) PublishedSnapshot {
        return .{
            .tree = self.published.tree,
            .slots = &self.published.slots,
            .schemas = &self.published.schemas,
            .seq = self.seq,
        };
    }

    /// Reset all state (pending and published) back to empty, seq to 0.
    pub fn reset(self: *SourceState) void {
        self.pending.deinit();
        self.published.deinit();
        self.pending = PendingState.init(self.backing_allocator);
        self.published = PublishedState.init(self.backing_allocator);
        self.seq = 0;
    }
};

// ── Tests ──────────────────────────────────────────────────────────

const testing = std.testing;

fn makeTextNode(id: u32, content: []const u8) VNode {
    return .{
        .id = id,
        .node_type = .text,
        .props = .{ .content = content },
        .children = &.{},
    };
}

test "SourceState: init, no pending, empty flush" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();

    try testing.expect(!state.hasPending());
    try testing.expectEqual(@as(u64, 0), state.seq);

    const messages = try state.flush(testing.allocator);
    defer testing.allocator.free(messages);
    try testing.expectEqual(@as(usize, 0), messages.len);
}

test "SourceState: setTree then flush then commit publishes tree and bumps seq" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();

    const root = makeTextNode(1, "hello");
    try state.setTree(root);
    try testing.expect(state.hasPending());

    const messages = try state.flush(testing.allocator);
    defer testing.allocator.free(messages);
    try testing.expectEqual(@as(usize, 1), messages.len);
    try testing.expectEqual(types.MessageType.tree, messages[0].messageType());
    try testing.expectEqualStrings("hello", messages[0].tree.root.props.content.?);

    // Pending must still be intact before commit (two-step: caller hasn't
    // confirmed the send yet).
    try testing.expect(state.hasPending());
    try testing.expectEqual(@as(u64, 0), state.seq);

    try state.commit();

    try testing.expect(!state.hasPending());
    try testing.expectEqual(@as(u64, 1), state.seq);
    const published = state.getPublished();
    try testing.expectEqualStrings("hello", published.tree.?.props.content.?);
}

test "SourceState: discard abandons pending without publishing" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();

    try state.setTree(makeTextNode(1, "hello"));
    const messages = try state.flush(testing.allocator);
    testing.allocator.free(messages);
    // simulate a failed send: don't commit, discard instead
    state.discard();

    try testing.expect(!state.hasPending());
    try testing.expectEqual(@as(u64, 0), state.seq);
    try testing.expect(state.getPublished().tree == null);
}

test "SourceState: failed send can retry — flush is idempotent until commit" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();

    try state.setTree(makeTextNode(1, "hello"));
    const first = try state.flush(testing.allocator);
    defer testing.allocator.free(first);
    // "send fails" — do not commit. Flush again: same pending state still there.
    const second = try state.flush(testing.allocator);
    defer testing.allocator.free(second);

    try testing.expectEqual(@as(usize, 1), second.len);
    try testing.expectEqualStrings("hello", second[0].tree.root.props.content.?);

    try state.commit();
    try testing.expectEqual(@as(u64, 1), state.seq);
}

test "SourceState: patch after setTree in the same window is preserved" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();

    try state.setTree(makeTextNode(1, "hello"));
    try state.patch(&.{.{ .target = 1, .set = .{ .content = "world" } }});

    const messages = try state.flush(testing.allocator);
    defer testing.allocator.free(messages);

    try testing.expectEqual(@as(usize, 2), messages.len);
    try testing.expectEqual(types.MessageType.tree, messages[0].messageType());
    try testing.expectEqual(types.MessageType.patch, messages[1].messageType());
    try testing.expectEqualStrings("world", messages[1].patch.ops[0].set.?.content.?);
}

test "SourceState: patch before setTree in the same window is dropped" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();

    try state.patch(&.{.{ .target = 1, .set = .{ .content = "stale" } }});
    try state.setTree(makeTextNode(1, "hello"));

    const messages = try state.flush(testing.allocator);
    defer testing.allocator.free(messages);

    // Only the TREE message — the pre-setTree patch was obsoleted.
    try testing.expectEqual(@as(usize, 1), messages.len);
    try testing.expectEqual(types.MessageType.tree, messages[0].messageType());
}

test "SourceState: multiple structural ops on one target preserve order, not collapse to last" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();

    try state.patch(&.{
        .{ .target = 5, .children_insert = .{ .index = 0, .node = makeTextNode(10, "a") } },
        .{ .target = 5, .children_insert = .{ .index = 1, .node = makeTextNode(11, "b") } },
    });

    const messages = try state.flush(testing.allocator);
    defer testing.allocator.free(messages);

    try testing.expectEqual(@as(usize, 1), messages.len);
    const ops = messages[0].patch.ops;
    try testing.expectEqual(@as(usize, 2), ops.len);
    try testing.expectEqual(@as(u32, 0), ops[0].children_insert.?.index);
    try testing.expectEqual(@as(u32, 1), ops[1].children_insert.?.index);
    try testing.expectEqualStrings("a", ops[0].children_insert.?.node.props.content.?);
    try testing.expectEqualStrings("b", ops[1].children_insert.?.node.props.content.?);
}

test "SourceState: per-target coalescing does not reorder ops across targets" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();

    // target 1 set, target 2 set, target 1 set again (should merge into
    // the FIRST position, not move to the end / reorder relative to
    // target 2's op).
    try state.patch(&.{
        .{ .target = 1, .set = .{ .content = "one-a" } },
        .{ .target = 2, .set = .{ .content = "two" } },
        .{ .target = 1, .set = .{ .content = "one-b" } },
    });

    const messages = try state.flush(testing.allocator);
    defer testing.allocator.free(messages);
    const ops = messages[0].patch.ops;

    // Two ops remain: target 1 (merged) and target 2, in original order.
    try testing.expectEqual(@as(usize, 2), ops.len);
    try testing.expectEqual(@as(u32, 1), ops[0].target);
    try testing.expectEqualStrings("one-b", ops[0].set.?.content.?);
    try testing.expectEqual(@as(u32, 2), ops[1].target);
    try testing.expectEqualStrings("two", ops[1].set.?.content.?);
}

test "SourceState: pure set after a structural patch on the same target does not erase it" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();

    try state.patch(&.{
        .{ .target = 1, .children_insert = .{ .index = 0, .node = makeTextNode(2, "child") } },
    });
    try state.patch(&.{
        .{ .target = 1, .set = .{ .content = "updated" } },
    });

    const messages = try state.flush(testing.allocator);
    defer testing.allocator.free(messages);
    const ops = messages[0].patch.ops;

    // Both ops must survive, in order: the structural insert, then the
    // separate pure-set (it must NOT merge into / overwrite the
    // structural op).
    try testing.expectEqual(@as(usize, 2), ops.len);
    try testing.expect(ops[0].children_insert != null);
    try testing.expect(ops[1].set != null);
    try testing.expectEqualStrings("updated", ops[1].set.?.content.?);
}

test "SourceState: pure set merges into a prior pure set for the same target" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();

    try state.patch(&.{.{ .target = 1, .set = .{ .content = "a", .color = .{ .literal = "red" } } }});
    try state.patch(&.{.{ .target = 1, .set = .{ .content = "b" } }});

    const messages = try state.flush(testing.allocator);
    defer testing.allocator.free(messages);
    const ops = messages[0].patch.ops;

    // Merged into a single op; content overwritten, color preserved
    // (last-write-wins per property).
    try testing.expectEqual(@as(usize, 1), ops.len);
    try testing.expectEqualStrings("b", ops[0].set.?.content.?);
    try testing.expectEqualStrings("red", ops[0].set.?.color.?.literal);
}

test "SourceState: defineSlot last-write-wins within a window" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();

    try state.defineSlot(300, .{ .other = .{ .kind_name = "a" } });
    try state.defineSlot(300, .{ .other = .{ .kind_name = "b" } });

    const messages = try state.flush(testing.allocator);
    defer testing.allocator.free(messages);

    try testing.expectEqual(@as(usize, 1), messages.len);
    try testing.expectEqualStrings("b", messages[0].define.value.other.kind_name);
}

test "SourceState: a new schema starts without rows" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();
    try testing.expectError(error.NoSchema, state.emitData(7, &.{.{ .text = "x" }}));
    try state.defineSchema(7, &.{.{ .name = "v1" }}, null);
    try state.emitData(7, &.{.{ .text = "under v1" }});
    try testing.expectError(error.WrongRow, state.emitData(7, &.{.{ .whole = 1 }}));
    try state.defineSchema(7, &.{.{ .name = "v2", .kind = .whole }}, null);
    try state.emitData(7, &.{.{ .whole = 42 }});
    try state.emitData(7, &.{.{ .whole = 43 }});

    // All rows in one message, and a viewer has them.
    var tree: types.RenderTree = .init(testing.allocator);
    defer tree.deinit();
    const messages = try state.flush(testing.allocator);
    defer testing.allocator.free(messages);
    try testing.expectEqual(@as(usize, 2), messages.len);
    try tree.applySchema(messages[0].schema);
    try testing.expectEqual(2, try tree.applyData(messages[1].data));
    try state.commit();
    // Also by a schema that was sent before.
    try state.emitData(7, &.{.{ .whole = 44 }});
    const later = try state.flush(testing.allocator);
    defer testing.allocator.free(later);
    try testing.expectEqual(@as(usize, 1), later.len);
    _ = try tree.applyData(later[0].data);
    const table = tree.tables.get(7).?;
    try testing.expectEqualStrings("v2", table.schema.fields[0].name);
    for (table.rows.items, 42..) |row, n| try testing.expectEqual(@as(i64, @intCast(n)), row[0].whole);
    // What cannot be read changes nothing.
    try testing.expect(if (tree.applyData(.{ .schema = 7, .records = &.{ later[0].data.records[0], "bad" } })) |_| false else |_| true);
    try testing.expect(if (tree.applySchema(.{ .slot = 7, .schema = "bad" })) |_| false else |_| true);
    try testing.expectError(error.NoSchema, tree.applyData(.{ .schema = 8, .records = &.{} }));
    try testing.expectEqual(3, tree.tables.get(7).?.rows.items.len);
}

test "SourceState: subscribe/unsubscribe last-write-wins and clear each other" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();

    try state.subscribe(&.{.{ .slot = 128 }});
    try state.unsubscribe(&.{128}); // cancels the pending subscribe

    const messages = try state.flush(testing.allocator);
    defer testing.allocator.free(messages);

    try testing.expectEqual(@as(usize, 1), messages.len);
    try testing.expectEqual(@as(usize, 0), messages[0].subscribe.subscriptions.len);
    try testing.expectEqual(@as(usize, 1), messages[0].subscribe.unsubscribe.len);
    try testing.expectEqual(@as(u32, 128), messages[0].subscribe.unsubscribe[0]);
}

test "SourceState: deep copy — mutating caller's VNode after setTree does not affect pending/published" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();

    var buf: [16]u8 = undefined;
    @memcpy(buf[0..5], "hello");
    var root = makeTextNode(1, buf[0..5]);
    try state.setTree(root);

    // Mutate the caller's original buffer after handing it to setTree.
    @memcpy(buf[0..5], "XXXXX");
    root.props.content = "mutated-entirely";

    const snapshot = state.getPendingSnapshot();
    try testing.expectEqualStrings("hello", snapshot.tree.?.props.content.?);

    try state.commit();
    const published = state.getPublished();
    try testing.expectEqualStrings("hello", published.tree.?.props.content.?);
}

test "SourceState: deep copy — mutating caller's PatchOp after patch() does not affect pending" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();

    var ops = [_]PatchOp{.{ .target = 1, .set = .{ .content = "original" } }};
    try state.patch(&ops);
    ops[0].set.?.content = "mutated";

    const snapshot = state.getPendingSnapshot();
    try testing.expectEqualStrings("original", snapshot.patches[0].set.?.content.?);
}

test "SourceState: reset clears pending, published, and seq" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();

    try state.setTree(makeTextNode(1, "hello"));
    const messages = try state.flush(testing.allocator);
    testing.allocator.free(messages);
    try state.commit();
    try testing.expectEqual(@as(u64, 1), state.seq);

    state.reset();

    try testing.expectEqual(@as(u64, 0), state.seq);
    try testing.expect(!state.hasPending());
    try testing.expect(state.getPublished().tree == null);
}

test "SourceState: commit is a no-op when nothing is pending" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();

    try state.commit();
    try testing.expectEqual(@as(u64, 0), state.seq);
}

test "SourceState: full mutation surface flushes in the documented message order" {
    var state = SourceState.init(testing.allocator);
    defer state.deinit();

    try state.defineSlot(300, .{ .other = .{ .kind_name = "x" } });
    try state.defineSchema(9, &.{.{ .name = "c" }}, null);
    try state.subscribe(&.{.{ .slot = 128 }});
    try state.setTree(makeTextNode(1, "root"));
    try state.patch(&.{.{ .target = 1, .set = .{ .content = "patched" } }});
    try state.emitData(9, &.{.{ .text = "row" }});

    const messages = try state.flush(testing.allocator);
    defer testing.allocator.free(messages);

    try testing.expectEqual(@as(usize, 6), messages.len);
    try testing.expectEqual(types.MessageType.define, messages[0].messageType());
    try testing.expectEqual(types.MessageType.schema, messages[1].messageType());
    try testing.expectEqual(types.MessageType.subscribe, messages[2].messageType());
    try testing.expectEqual(types.MessageType.tree, messages[3].messageType());
    try testing.expectEqual(types.MessageType.patch, messages[4].messageType());
    try testing.expectEqual(types.MessageType.data, messages[5].messageType());
}
