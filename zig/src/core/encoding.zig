// encoding.zig — Canonical Viewport Protocol Encoding (Zig port).
//
// Mirrors ../../../src/protocol/encoding.ts exactly: `[opcode, ...args]`
// CBOR tuples with integer-keyed property maps (../../../src/core/prop-keys.ts),
// verified byte-for-byte against ../../../tests/golden/payloads.json by
// golden_payloads.zig. See ../../../specs/protocol.md §1.4 "Canonical
// Encoding" for the normative opcode table, EnvKey registry, and the
// unknown-field passthrough policy this file implements.
//
// `types.ProtocolMessage` (used by viewer/viewer.zig's `processMessage`) has
// no ERROR/UPDATE variant — adding one would break that file's exhaustive
// switch, and viewer/ is out of this file's ownership. `WireMessage` here is
// this module's own superset: every ProtocolMessage variant plus `.error_msg`
// and `.update`, covering all 11 opcodes. Callers that need a `ProtocolMessage`
// for `Viewer.processMessage` get one via `WireMessage.asProtocolMessage()`
// for the 8 variants that support it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const expr_mod = @import("expr.zig");
const cbor = @import("cbor.zig");
const wire = @import("wire.zig");

const Value = cbor.Value;
const Entry = cbor.Entry;
const MapKey = cbor.MapKey;
const CellValue = expr_mod.CellValue;

const props_mod = @import("props.zig");
const narrow = props_mod.integer;

pub const EncodingError = Allocator.Error || cbor.CborError || error{
    UnknownOpcode,
    UnsupportedMessage,
    UnsupportedValue,
    InvalidVector,
};

// ── Opcodes (specs/protocol.md §1.4) ────────────────────────────────
//
// Opcodes are their own numbering — never the raw MessageType byte. Every
// WireMessage variant has an explicit encode/decode case; there is no
// generic "pass msg_type through" default (see the TS reference's comment
// on why: MessageType.REGION (0x07) numerically equals OP_ENV (7), so a
// passthrough default would silently mis-decode a REGION as ENV).

pub const OP_SET: i64 = 0; // DEFINE(slot, value)
pub const OP_DEL: i64 = 1; // reserved: future slot deletion
pub const OP_PATCH: i64 = 2; // PATCH(ops)
pub const OP_TREE: i64 = 3; // TREE(root)
pub const OP_DATA: i64 = 4; // DATA(schema?, row)
pub const OP_SCHEMA: i64 = 5; // SCHEMA(slot, columns)
pub const OP_INPUT: i64 = 6; // INPUT(event) — retired, decode tolerance only
pub const OP_ENV: i64 = 7; // ENV(env)
pub const OP_ERROR: i64 = 8; // ERROR(code, message, slot?, node?)
pub const OP_UPDATE: i64 = 9; // UPDATE([[slot, value, seq, attach?], ...])
pub const OP_SUBSCRIBE: i64 = 10; // SUBSCRIBE([subscriptions[], unsubscribe[]])

// ── NodeKey / PatchKey / InputKey / SchemaKey / EnvKey ──────────────
//
// Mirrors ../../../src/core/prop-keys.ts's enums exactly (same integer
// values — this is the authoritative cross-language mapping).

/// The node's own fields. Its properties are in props.zig.
pub const NodeKey = struct {
    pub const ID: i64 = 0;
    pub const TYPE: i64 = 1;
    pub const CHILDREN: i64 = 2;
};

pub const PatchKey = struct {
    pub const TARGET: i64 = 0;
    pub const SET: i64 = 1;
    pub const REMOVE: i64 = 2;
    pub const REPLACE: i64 = 3;
    pub const CHILDREN_INSERT: i64 = 4;
    pub const CHILDREN_REMOVE: i64 = 5;
    pub const CHILDREN_MOVE: i64 = 6;
    pub const TRANSITION: i64 = 7;
    pub const INDEX: i64 = 8;
    pub const NODE: i64 = 9;
    pub const FROM: i64 = 10;
    pub const TO: i64 = 11;
};

pub const SchemaKey = struct {
    pub const ID: i64 = 0;
    pub const NAME: i64 = 1;
    pub const TYPE: i64 = 2;
    pub const UNIT: i64 = 3;
    pub const FORMAT: i64 = 4;
};

pub const SlotKey = struct {
    pub const KIND: i64 = 0;
};

pub const EnvKey = struct {
    pub const VIEWPORT_VERSION: i64 = 0;
    pub const SIZE_UNIT: i64 = 1;
    pub const DISPLAY_WIDTH: i64 = 2;
    pub const DISPLAY_HEIGHT: i64 = 3;
    pub const PIXEL_DENSITY: i64 = 4;
    pub const PHYSICAL_WIDTH_MM: i64 = 5;
    pub const PHYSICAL_HEIGHT_MM: i64 = 6;
    pub const GPU: i64 = 7;
    pub const GPU_API: i64 = 8;
    pub const COLOR_DEPTH: i64 = 9;
    pub const VIDEO_DECODE: i64 = 10;
    pub const REMOTE: i64 = 11;
    pub const LATENCY_MS: i64 = 12;
    pub const TEXT_METRICS: i64 = 13;
};

// ── WireMessage: this module's message superset ─────────────────────

pub const WireMessage = union(enum) {
    define: types.DefineMessage,
    tree: types.TreeMessage,
    patch: types.PatchMessage,
    data: types.DataMessage,
    schema: types.SchemaMessage,
    input_msg: types.InputMessage,
    env: types.EnvMessage,
    error_msg: types.ErrorMessage,
    update: types.UpdateMessage,
    subscribe: types.SubscribeMessage,

    /// Convert to `types.ProtocolMessage` for `Viewer.processMessage`, for
    /// the 8 variants it supports. Returns null for `.error_msg`/`.update`
    /// (types.ProtocolMessage has no such variant — see this file's header).
    pub fn asProtocolMessage(self: WireMessage) ?types.ProtocolMessage {
        return switch (self) {
            .define => |m| .{ .define = m },
            .tree => |m| .{ .tree = m },
            .patch => |m| .{ .patch = m },
            .data => |m| .{ .data = m },
            .schema => |m| .{ .schema = m },
            .input_msg => |m| .{ .input_msg = m },
            .env => |m| .{ .env = m },
            .subscribe => |m| .{ .subscribe = m },
            .error_msg, .update => null,
        };
    }

    pub fn fromProtocolMessage(msg: types.ProtocolMessage) WireMessage {
        return switch (msg) {
            .define => |m| .{ .define = m },
            .tree => |m| .{ .tree = m },
            .patch => |m| .{ .patch = m },
            .data => |m| .{ .data = m },
            .schema => |m| .{ .schema = m },
            .input_msg => |m| .{ .input_msg = m },
            .env => |m| .{ .env = m },
            .subscribe => |m| .{ .subscribe = m },
        };
    }

    pub fn messageType(self: WireMessage) types.MessageType {
        return switch (self) {
            .define => .define,
            .tree => .tree,
            .patch => .patch,
            .data => .data,
            .schema => .schema,
            .input_msg => .input,
            .env => .env,
            .error_msg => .error_msg,
            .update => .update,
            .subscribe => .subscribe,
        };
    }
};

// ── Public API ───────────────────────────────────────────────────────

/// Encode a WireMessage to canonical CBOR payload bytes. Caller owns the
/// returned slice.
pub fn encodeMessage(allocator: Allocator, msg: WireMessage) EncodingError![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tuple = try messageToValue(arena, msg);
    return cbor.encodeValue(allocator, tuple);
}

/// Decode a canonical CBOR payload into a `WireMessage`. All string/slice
/// data in the result is allocated from `allocator` (deep-owned — free
/// with `deinitMessage`, or let an arena reclaim it).
pub fn decodeMessage(allocator: Allocator, data: []const u8) EncodingError!WireMessage {
    const value = try cbor.decodeValue(allocator, data);
    return valueToMessage(allocator, value);
}

/// Encode a WireMessage as a full wire frame: 24-byte header + CBOR payload.
pub fn encodeWireFrame(allocator: Allocator, msg: WireMessage, session: u64, seq: u64) EncodingError![]u8 {
    const payload = try encodeMessage(allocator, msg);
    defer allocator.free(payload);
    return wire.encodeFrame(allocator, msg.messageType(), payload, session, seq);
}

/// Decode a full wire frame into its header and `WireMessage`.
pub fn decodeWireFrame(allocator: Allocator, data: []const u8) EncodingError!struct { header: types.FrameHeader, message: WireMessage } {
    const parsed = wire.decodeFrame(data) orelse return error.InvalidCbor;
    const message = try decodeMessage(allocator, parsed.payload);
    return .{ .header = parsed.header, .message = message };
}

// ── Encode: WireMessage -> cbor.Value ───────────────────────────────

fn messageToValue(a: Allocator, msg: WireMessage) EncodingError!Value {
    return switch (msg) {
        .define => |m| Value{ .array = try dupeArr(a, &.{
            Value.int(OP_SET),
            Value.int(m.slot),
            try encodeSlotValue(a, m.value),
        }) },
        .tree => |m| Value{ .array = try dupeArr(a, &.{
            Value.int(OP_TREE),
            try encodeNode(a, m.root),
        }) },
        .patch => |m| blk: {
            const ops = try a.alloc(Value, m.ops.len);
            for (m.ops, 0..) |op, i| ops[i] = try encodePatchOp(a, op);
            break :blk Value{ .array = try dupeArr(a, &.{
                Value.int(OP_PATCH),
                .{ .array = ops },
            }) };
        },
        .data => |m| blk: {
            const schema_val: Value = if (m.schema_ref) |s| Value.int(s) else .null_val;
            break :blk Value{ .array = try dupeArr(a, &.{
                Value.int(OP_DATA),
                schema_val,
                try encodeDataRow(a, m.row, m.row_keys),
            }) };
        },
        .schema => |m| blk: {
            const cols = try a.alloc(Value, m.columns.len);
            for (m.columns, 0..) |c, i| cols[i] = try encodeSchemaColumn(a, c);
            break :blk Value{ .array = try dupeArr(a, &.{
                Value.int(OP_SCHEMA),
                Value.int(m.slot),
                .{ .array = cols },
            }) };
        },
        .input_msg => |m| Value{ .array = try dupeArr(a, &.{
            Value.int(OP_INPUT),
            try encodeInputEvent(a, m.event),
        }) },
        .env => |m| Value{ .array = try dupeArr(a, &.{
            Value.int(OP_ENV),
            try encodeEnv(a, m.env_info),
        }) },
        .error_msg => |m| Value{ .array = try dupeArr(a, &.{
            Value.int(OP_ERROR),
            .{ .string = m.code },
            .{ .string = m.message },
            if (m.slot) |s| Value.int(s) else Value.null_val,
            if (m.node) |n| Value.int(n) else Value.null_val,
        }) },
        .update => |m| blk: {
            const updates = try a.alloc(Value, m.updates.len);
            for (m.updates, 0..) |u, i| {
                const attach_val: Value = if (u.attach.len == 0) .null_val else attach_blk: {
                    const entries = try a.alloc(Entry, u.attach.len);
                    for (u.attach, 0..) |ae, j| {
                        // Wire shape: string-keyed map ({"140": 100, ...}) —
                        // matches the TS reference, whose `attach` is a
                        // plain JS object (Record<number, unknown>), where
                        // object keys are always strings even for numeric
                        // property names. See encoding.ts's encodeSlotValue
                        // comment area / this file's header for the
                        // corresponding golden vector.
                        const key_str = try std.fmt.allocPrint(a, "{d}", .{ae.slot});
                        entries[j] = .{ .key = .{ .str = key_str }, .value = try encodeCellValue(a, ae.value) };
                    }
                    break :attach_blk .{ .map = entries };
                };
                updates[i] = .{ .array = try dupeArr(a, &.{
                    Value.int(u.slot),
                    try encodeCellValue(a, u.value),
                    Value.int(u.seq),
                    attach_val,
                }) };
            }
            break :blk Value{ .array = try dupeArr(a, &.{
                Value.int(OP_UPDATE),
                .{ .array = updates },
            }) };
        },
        .subscribe => |m| blk: {
            const subs = try a.alloc(Value, m.subscriptions.len);
            for (m.subscriptions, 0..) |s, i| {
                const attach_val: Value = if (s.attach.len == 0) .null_val else attach_blk: {
                    const items = try a.alloc(Value, s.attach.len);
                    for (s.attach, 0..) |slot, j| items[j] = Value.int(slot);
                    break :attach_blk .{ .array = items };
                };
                subs[i] = .{ .array = try dupeArr(a, &.{
                    Value.int(s.slot),
                    if (s.max_rate_hz) |r| Value.num(r) else Value.null_val,
                    if (s.debounce_ms) |d| Value.int(d) else Value.null_val,
                    .{ .string = coalesceToString(s.coalesce) },
                    attach_val,
                }) };
            }
            const unsub = try a.alloc(Value, m.unsubscribe.len);
            for (m.unsubscribe, 0..) |slot, i| unsub[i] = Value.int(slot);
            break :blk Value{ .array = try dupeArr(a, &.{
                Value.int(OP_SUBSCRIBE),
                .{ .array = subs },
                .{ .array = unsub },
            }) };
        },
    };
}

// `CellSubscription.coalesce` defaults to `.latest` in types.zig (a plain
// `CoalesceMode`, not `?CoalesceMode`) because viewer/viewer_core.zig and
// viewer/viewer.zig — both out of this file's ownership — compare it
// directly with `== .latest` and would fail to build against an optional.
// This means decode cannot preserve "coalesce was omitted on the wire" vs.
// "coalesce was explicitly 'latest'": both collapse to `.latest` in
// memory, and this encoder always re-emits it explicitly on encode. This
// is a **known, principled exception** to exact re-encode for exactly one
// golden vector field: `subscribe-with-policy`'s first subscription (slot
// 130) has `coalesce: null` on the wire (attach is set, nothing else is),
// and re-encoding what this codec decoded from it produces `"latest"` in
// that slot instead of `null` — a semantically equivalent but not
// byte-identical payload. See golden_payloads.zig's per-vector notes for
// how this is tested (decode-only assertion for that one vector's exact
// shape, plus a full round-trip check that confirms the *decoded value*
// is unaffected).
fn coalesceToString(c: types.CoalesceMode) []const u8 {
    return switch (c) {
        .latest => "latest",
        .batch => "batch",
    };
}

fn dupeArr(a: Allocator, items: []const Value) Allocator.Error![]Value {
    return a.dupe(Value, items);
}

fn encodeCellValue(a: Allocator, v: CellValue) EncodingError!Value {
    return switch (v) {
        .number => |n| Value.num(n),
        .string => |s| Value{ .string = s },
        .boolean => |b| Value{ .boolean = b },
        .expr => |e| blk: {
            const items = try a.alloc(Value, 1 + e.args.len);
            items[0] = .{ .string = e.op };
            for (e.args, 0..) |arg, i| items[i + 1] = try encodeCellValue(a, arg);
            break :blk .{ .array = items };
        },
        .compound => |c| blk: {
            const entries = try a.alloc(Entry, c.entries.len);
            for (c.entries, 0..) |ce, i| {
                entries[i] = .{ .key = .{ .str = ce.state }, .value = try encodeCellValue(a, ce.value) };
            }
            const states_map = Value{ .map = entries };
            const outer = try a.alloc(Entry, 1);
            outer[0] = .{ .key = .{ .str = "states" }, .value = states_map };
            break :blk .{ .map = outer };
        },
        .raw => return error.UnsupportedValue, // raw opaque objects never cross the wire (viewer-internal only)
    };
}

fn encodeSlotValue(a: Allocator, v: types.SlotValue) EncodingError!Value {
    // Matches the TS reference's encodeSlotValue: `kind` gets integer key 0
    // (SlotKey.KIND); every other field keeps its string key, since slot
    // values are open-ended. Only `.cell` is implemented on the Zig side
    // today (see types.zig's SlotValue doc comment: every other kind is an
    // opaque, unvalidated legacy passthrough not exercised by DEFINE over
    // the wire in this codebase yet).
    return switch (v) {
        .cell => |c| blk: {
            const entries = try a.alloc(Entry, 2);
            entries[0] = .{ .key = .{ .int = SlotKey.KIND }, .value = .{ .string = "cell" } };
            entries[1] = .{ .key = .{ .str = "value" }, .value = try encodeCellValue(a, c) };
            break :blk .{ .map = entries };
        },
        else => error.UnsupportedMessage,
    };
}

fn encodeNode(a: Allocator, node: types.VNode) EncodingError!Value {
    var entries: std.ArrayList(Entry) = .empty;
    try entries.append(a, .{ .key = .{ .int = NodeKey.ID }, .value = Value.int(node.id) });
    try entries.append(a, .{ .key = .{ .int = NodeKey.TYPE }, .value = .{ .string = node.node_type.toString() } });

    try props_mod.encode(a, &node.props, &entries);

    if (node.children.len > 0) {
        const kids = try a.alloc(Value, node.children.len);
        for (node.children, 0..) |c, i| kids[i] = try encodeNode(a, c);
        try entries.append(a, .{ .key = .{ .int = NodeKey.CHILDREN }, .value = .{ .array = kids } });
    }

    return .{ .map = try entries.toOwnedSlice(a) };
}

fn encodePatchOp(a: Allocator, op: types.PatchOp) EncodingError!Value {
    var entries: std.ArrayList(Entry) = .empty;
    try entries.append(a, .{ .key = .{ .int = PatchKey.TARGET }, .value = Value.int(op.target) });

    if (op.set) |set_props| {
        var set_entries: std.ArrayList(Entry) = .empty;
        try props_mod.encode(a, &set_props, &set_entries);
        try entries.append(a, .{ .key = .{ .int = PatchKey.SET }, .value = .{ .map = try set_entries.toOwnedSlice(a) } });
    }
    if (op.remove) try entries.append(a, .{ .key = .{ .int = PatchKey.REMOVE }, .value = .{ .boolean = true } });
    if (op.replace) |node| try entries.append(a, .{ .key = .{ .int = PatchKey.REPLACE }, .value = try encodeNode(a, node) });

    if (op.children_insert) |ci| {
        const ci_entries = try a.alloc(Entry, 2);
        ci_entries[0] = .{ .key = .{ .int = PatchKey.INDEX }, .value = Value.int(ci.index) };
        ci_entries[1] = .{ .key = .{ .int = PatchKey.NODE }, .value = try encodeNode(a, ci.node) };
        try entries.append(a, .{ .key = .{ .int = PatchKey.CHILDREN_INSERT }, .value = .{ .map = ci_entries } });
    }
    if (op.children_remove) |cr| {
        const cr_entries = try a.alloc(Entry, 1);
        cr_entries[0] = .{ .key = .{ .int = PatchKey.INDEX }, .value = Value.int(cr.index) };
        try entries.append(a, .{ .key = .{ .int = PatchKey.CHILDREN_REMOVE }, .value = .{ .map = cr_entries } });
    }
    if (op.children_move) |cm| {
        const cm_entries = try a.alloc(Entry, 2);
        cm_entries[0] = .{ .key = .{ .int = PatchKey.FROM }, .value = Value.int(cm.from) };
        cm_entries[1] = .{ .key = .{ .int = PatchKey.TO }, .value = Value.int(cm.to) };
        try entries.append(a, .{ .key = .{ .int = PatchKey.CHILDREN_MOVE }, .value = .{ .map = cm_entries } });
    }
    if (op.transition_ref) |t| try entries.append(a, .{ .key = .{ .int = PatchKey.TRANSITION }, .value = Value.int(t) });

    return .{ .map = try entries.toOwnedSlice(a) };
}

fn encodeInputEvent(a: Allocator, e: types.InputEvent) Allocator.Error!Value {
    // InputKey mapping mirrors prop-keys.ts's InputKey; kept local since
    // OP_INPUT is decode-tolerance-only (retired message, §2 note).
    var entries: std.ArrayList(Entry) = .empty;
    if (e.target) |v| try entries.append(a, .{ .key = .{ .int = 0 }, .value = Value.int(v) });
    try entries.append(a, .{ .key = .{ .int = 1 }, .value = .{ .string = e.kind.toString() } });
    if (e.key_name) |v| try entries.append(a, .{ .key = .{ .int = 2 }, .value = .{ .string = v } });
    if (e.value) |v| try entries.append(a, .{ .key = .{ .int = 3 }, .value = .{ .string = v } });
    if (e.x) |v| try entries.append(a, .{ .key = .{ .int = 4 }, .value = Value.num(v) });
    if (e.y) |v| try entries.append(a, .{ .key = .{ .int = 5 }, .value = Value.num(v) });
    if (e.button) |v| try entries.append(a, .{ .key = .{ .int = 6 }, .value = Value.int(v) });
    if (e.action) |v| try entries.append(a, .{ .key = .{ .int = 7 }, .value = .{ .string = v } });
    if (e.scroll_top) |v| try entries.append(a, .{ .key = .{ .int = 8 }, .value = Value.num(v) });
    if (e.scroll_left) |v| try entries.append(a, .{ .key = .{ .int = 9 }, .value = Value.num(v) });
    return .{ .map = try entries.toOwnedSlice(a) };
}

fn encodeSchemaColumn(a: Allocator, c: types.SchemaColumn) Allocator.Error!Value {
    var entries: std.ArrayList(Entry) = .empty;
    try entries.append(a, .{ .key = .{ .int = SchemaKey.ID }, .value = Value.int(c.id) });
    try entries.append(a, .{ .key = .{ .int = SchemaKey.NAME }, .value = .{ .string = c.name } });
    try entries.append(a, .{ .key = .{ .int = SchemaKey.TYPE }, .value = .{ .string = c.col_type.toString() } });
    if (c.unit) |v| try entries.append(a, .{ .key = .{ .int = SchemaKey.UNIT }, .value = .{ .string = v } });
    if (c.format) |v| try entries.append(a, .{ .key = .{ .int = SchemaKey.FORMAT }, .value = .{ .string = v } });
    return .{ .map = try entries.toOwnedSlice(a) };
}

fn encodeDataValue(v: types.DataValue) Value {
    return switch (v) {
        .string => |s| .{ .string = s },
        .int => |i| Value.int(i),
        .uint => |u| .{ .uint = u },
        .float => |f| .{ .float = f },
        .boolean => |b| .{ .boolean = b },
        .null_val => .null_val,
    };
}

/// A DATA row is either a positional array (`row_keys == null`, the
/// common case) or a dict (string-keyed map, `row_keys` names each
/// positional entry in `row`) — mirrors the TS reference's
/// `DataMessage.row: unknown[] | Record<string, unknown>`. See
/// `types.DataMessage.row_keys`'s doc comment for why field names live in
/// a side array rather than widening `DataRow` itself.
fn encodeDataRow(a: Allocator, row: types.DataRow, row_keys: ?[]const []const u8) Allocator.Error!Value {
    if (row_keys) |keys| {
        const entries = try a.alloc(Entry, row.len);
        for (row, 0..) |v, i| entries[i] = .{ .key = .{ .str = keys[i] }, .value = encodeDataValue(v) };
        return .{ .map = entries };
    }
    const items = try a.alloc(Value, row.len);
    for (row, 0..) |v, i| items[i] = encodeDataValue(v);
    return .{ .array = items };
}

fn encodeEnv(a: Allocator, env: types.EnvInfo) Allocator.Error!Value {
    var entries: std.ArrayList(Entry) = .empty;
    try entries.append(a, .{ .key = .{ .int = EnvKey.VIEWPORT_VERSION }, .value = Value.int(env.viewport_version) });
    if (env.size_unit) |v| try entries.append(a, .{ .key = .{ .int = EnvKey.SIZE_UNIT }, .value = .{ .string = v } });
    try entries.append(a, .{ .key = .{ .int = EnvKey.DISPLAY_WIDTH }, .value = Value.int(env.display_width) });
    try entries.append(a, .{ .key = .{ .int = EnvKey.DISPLAY_HEIGHT }, .value = Value.int(env.display_height) });
    try entries.append(a, .{ .key = .{ .int = EnvKey.PIXEL_DENSITY }, .value = Value.num(env.pixel_density) });
    if (env.physical_width_mm) |v| try entries.append(a, .{ .key = .{ .int = EnvKey.PHYSICAL_WIDTH_MM }, .value = Value.num(v) });
    if (env.physical_height_mm) |v| try entries.append(a, .{ .key = .{ .int = EnvKey.PHYSICAL_HEIGHT_MM }, .value = Value.num(v) });
    try entries.append(a, .{ .key = .{ .int = EnvKey.GPU }, .value = .{ .boolean = env.gpu } });
    if (env.gpu_api) |v| try entries.append(a, .{ .key = .{ .int = EnvKey.GPU_API }, .value = .{ .string = v } });
    try entries.append(a, .{ .key = .{ .int = EnvKey.COLOR_DEPTH }, .value = Value.int(env.color_depth) });
    if (env.video_decode) |vd| {
        const items = try a.alloc(Value, vd.len);
        for (vd, 0..) |s, i| items[i] = .{ .string = s };
        try entries.append(a, .{ .key = .{ .int = EnvKey.VIDEO_DECODE }, .value = .{ .array = items } });
    }
    try entries.append(a, .{ .key = .{ .int = EnvKey.REMOTE }, .value = .{ .boolean = env.remote } });
    try entries.append(a, .{ .key = .{ .int = EnvKey.LATENCY_MS }, .value = Value.num(env.latency_ms) });
    if (env.text_metrics) |tm| try entries.append(a, .{ .key = .{ .int = EnvKey.TEXT_METRICS }, .value = .{ .string = tm.toString() } });
    return .{ .map = try entries.toOwnedSlice(a) };
}

// ── String <-> enum tables (local to this codec) ────────────────────

fn columnTypeFromString(s: []const u8) ?types.ColumnType {
    const map = std.StaticStringMap(types.ColumnType).initComptime(.{
        .{ "string", .string },   .{ "uint64", .uint64 }, .{ "int64", .int64 },
        .{ "float64", .float64 }, .{ "bool", .bool },     .{ "timestamp", .timestamp },
    });
    return map.get(s);
}

fn inputKindFromString(s: []const u8) ?types.InputKind {
    const map = std.StaticStringMap(types.InputKind).initComptime(.{
        .{ "click", .click },                   .{ "hover", .hover },
        .{ "focus", .focus },                   .{ "blur", .blur },
        .{ "key", .key },                       .{ "value_change", .value_change },
        .{ "canvas_pointer", .canvas_pointer }, .{ "canvas_key", .canvas_key },
        .{ "scroll", .scroll },                 .{ "pointer_down", .pointer_down },
        .{ "pointer_up", .pointer_up },         .{ "pointer_move", .pointer_move },
    });
    return map.get(s);
}

// ── Decode: cbor.Value -> WireMessage ───────────────────────────────

fn expectArr(v: Value) EncodingError![]const Value {
    return v.asArray() catch error.InvalidVector;
}

pub fn valueToMessage(a: Allocator, value: Value) EncodingError!WireMessage {
    const tuple = try expectArr(value);
    if (tuple.len == 0) return error.InvalidVector;
    const op = tuple[0].asI64() catch return error.InvalidVector;

    const least: usize = switch (op) {
        OP_TREE, OP_PATCH, OP_INPUT, OP_ENV, OP_UPDATE => 2,
        else => 3,
    };
    if (tuple.len < least) return error.InvalidVector;

    return switch (op) {
        OP_SET => .{ .define = .{
            .slot = try narrow(u32, tuple[1]),
            .value = try decodeSlotValue(a, tuple[2]),
        } },
        OP_TREE => .{ .tree = .{ .root = try decodeNode(a, tuple[1]) } },
        OP_PATCH => blk: {
            const ops_arr = try expectArr(tuple[1]);
            const ops = try a.alloc(types.PatchOp, ops_arr.len);
            for (ops_arr, 0..) |ov, i| ops[i] = try decodePatchOp(a, ov);
            break :blk .{ .patch = .{ .ops = ops } };
        },
        OP_DATA => blk: {
            const row_decoded = try decodeDataRow(a, tuple[2]);
            break :blk .{ .data = .{
                .schema_ref = if (tuple[1].isNull()) null else try narrow(u32, tuple[1]),
                .row = row_decoded.row,
                .row_keys = row_decoded.keys,
            } };
        },
        OP_SCHEMA => blk: {
            const cols_arr = try expectArr(tuple[2]);
            const cols = try a.alloc(types.SchemaColumn, cols_arr.len);
            for (cols_arr, 0..) |cv, i| cols[i] = try decodeSchemaColumn(cv);
            break :blk .{ .schema = .{ .slot = try narrow(u32, tuple[1]), .columns = cols } };
        },
        OP_INPUT => .{ .input_msg = .{ .event = try decodeInputEvent(tuple[1]) } },
        OP_ENV => .{ .env = .{ .env_info = try decodeEnv(a, tuple[1]) } },
        OP_ERROR => .{ .error_msg = .{
            .code = try tuple[1].asString(),
            .message = try tuple[2].asString(),
            .slot = if (tuple.len > 3 and !tuple[3].isNull()) try narrow(u32, tuple[3]) else null,
            .node = if (tuple.len > 4 and !tuple[4].isNull()) try narrow(u32, tuple[4]) else null,
        } },
        OP_UPDATE => blk: {
            const updates_arr = try expectArr(tuple[1]);
            const updates = try a.alloc(types.CellUpdateWire, updates_arr.len);
            for (updates_arr, 0..) |uv, i| {
                const ut = try expectArr(uv);
                if (ut.len < 3) return error.InvalidVector;
                const attach: []const types.AttachEntryWire = if (ut.len > 3 and !ut[3].isNull()) attach_blk: {
                    const attach_map = try ut[3].asMap();
                    const items = try a.alloc(types.AttachEntryWire, attach_map.len);
                    for (attach_map, 0..) |e, j| {
                        const slot_str = switch (e.key) {
                            .str => |s| s,
                            .int => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
                        };
                        const slot = std.fmt.parseInt(u32, slot_str, 10) catch return error.InvalidVector;
                        items[j] = .{ .slot = slot, .value = try decodeCellValue(a, e.value) };
                    }
                    break :attach_blk items;
                } else &.{};
                updates[i] = .{
                    .slot = try narrow(u32, ut[0]),
                    .value = try decodeCellValue(a, ut[1]),
                    .seq = try narrow(u32, ut[2]),
                    .attach = attach,
                };
            }
            break :blk .{ .update = .{ .updates = updates } };
        },
        OP_SUBSCRIBE => blk: {
            const subs_arr = try expectArr(tuple[1]);
            const subs = try a.alloc(types.CellSubscription, subs_arr.len);
            for (subs_arr, 0..) |sv, i| {
                const st = try expectArr(sv);
                if (st.len < 1) return error.InvalidVector;
                const max_rate: ?f64 = if (st.len > 1 and !st[1].isNull()) try st[1].asF64() else null;
                const debounce: ?u32 = if (st.len > 2 and !st[2].isNull()) try narrow(u32, st[2]) else null;
                const coalesce: types.CoalesceMode = if (st.len > 3 and !st[3].isNull()) blk2: {
                    const s = try st[3].asString();
                    break :blk2 if (std.mem.eql(u8, s, "batch")) .batch else .latest;
                } else .latest;
                const attach: []const u32 = if (st.len > 4 and !st[4].isNull()) attach_blk: {
                    const attach_arr = try expectArr(st[4]);
                    const items = try a.alloc(u32, attach_arr.len);
                    for (attach_arr, 0..) |av, j| items[j] = try narrow(u32, av);
                    break :attach_blk items;
                } else &.{};
                subs[i] = .{
                    .slot = try narrow(u32, st[0]),
                    .max_rate_hz = max_rate,
                    .debounce_ms = debounce,
                    .coalesce = coalesce,
                    .attach = attach,
                };
            }
            const unsub_arr = try expectArr(tuple[2]);
            const unsub = try a.alloc(u32, unsub_arr.len);
            for (unsub_arr, 0..) |uv, i| unsub[i] = try narrow(u32, uv);
            break :blk .{ .subscribe = .{ .subscriptions = subs, .unsubscribe = unsub } };
        },
        else => error.UnknownOpcode,
    };
}

fn decodeCellValue(a: Allocator, v: Value) EncodingError!CellValue {
    return switch (v) {
        .float => |f| .{ .number = f },
        .uint => |u| .{ .number = @floatFromInt(u) },
        .negint => |n| .{ .number = @floatFromInt(n) },
        .string => |s| .{ .string = s },
        .boolean => |b| .{ .boolean = b },
        .array => |arr| blk: {
            if (arr.len == 0 or arr[0] != .string) return error.InvalidVector;
            const args = try a.alloc(CellValue, arr.len - 1);
            for (arr[1..], 0..) |item, i| args[i] = try decodeCellValue(a, item);
            break :blk .{ .expr = .{ .op = arr[0].string, .args = args } };
        },
        .map => |entries| blk: {
            // Only the `{states: {...}}` compound shape is supported —
            // this is the only map-shaped CellValue the wire carries
            // (see expr.ts's CompoundValue / expr.zig's Compound).
            for (entries) |e| {
                if (e.key == .str and std.mem.eql(u8, e.key.str, "states")) {
                    const states_map = try e.value.asMap();
                    const compound_entries = try a.alloc(expr_mod.CompoundEntry, states_map.len);
                    for (states_map, 0..) |se, i| {
                        const state_name = switch (se.key) {
                            .str => |s| s,
                            .int => return error.InvalidVector,
                        };
                        compound_entries[i] = .{ .state = state_name, .value = try decodeCellValue(a, se.value) };
                    }
                    break :blk .{ .compound = .{ .entries = compound_entries } };
                }
            }
            return error.InvalidVector;
        },
        .bytes, .null_val => error.UnsupportedValue,
    };
}

fn decodeSlotValue(a: Allocator, v: Value) EncodingError!types.SlotValue {
    const kind_val = v.mapGetInt(SlotKey.KIND) orelse return error.InvalidVector;
    const kind = try kind_val.asString();
    if (!std.mem.eql(u8, kind, "cell")) return error.UnsupportedMessage; // legacy kinds not carried over the wire yet
    const value_val = v.mapGetStr("value") orelse return error.InvalidVector;
    return .{ .cell = try decodeCellValue(a, value_val) };
}

fn decodeNode(a: Allocator, v: Value) EncodingError!types.VNode {
    const entries = try v.asMap();
    const id_val = v.mapGetInt(NodeKey.ID) orelse return error.InvalidVector;
    const type_val = v.mapGetInt(NodeKey.TYPE) orelse return error.InvalidVector;
    const type_str = try type_val.asString();
    const node_type = types.NodeType.fromString(type_str) orelse return error.InvalidVector;

    const props = try props_mod.decode(a, entries, &.{ NodeKey.ID, NodeKey.TYPE, NodeKey.CHILDREN });

    var children: []types.VNode = &.{};
    if (v.mapGetInt(NodeKey.CHILDREN)) |cv| {
        const child_arr = try expectArr(cv);
        const kids = try a.alloc(types.VNode, child_arr.len);
        for (child_arr, 0..) |c, i| kids[i] = try decodeNode(a, c);
        children = kids;
    }

    return .{
        .id = try narrow(u32, id_val),
        .node_type = node_type,
        .props = props,
        .children = children,
    };
}

fn decodePatchOp(a: Allocator, v: Value) EncodingError!types.PatchOp {
    const target_val = v.mapGetInt(PatchKey.TARGET) orelse return error.InvalidVector;
    var op = types.PatchOp{ .target = try narrow(u32, target_val) };

    if (v.mapGetInt(PatchKey.SET)) |set_val| {
        op.set = try props_mod.decode(a, try set_val.asMap(), &.{});
    }
    if (v.mapGetInt(PatchKey.REMOVE)) |rv| op.remove = try rv.asBool();
    if (v.mapGetInt(PatchKey.REPLACE)) |rv| op.replace = try decodeNode(a, rv);

    if (v.mapGetInt(PatchKey.CHILDREN_INSERT)) |ci| {
        const index_val = ci.mapGetInt(PatchKey.INDEX) orelse return error.InvalidVector;
        const node_val = ci.mapGetInt(PatchKey.NODE) orelse return error.InvalidVector;
        op.children_insert = .{ .index = try narrow(u32, index_val), .node = try decodeNode(a, node_val) };
    }
    if (v.mapGetInt(PatchKey.CHILDREN_REMOVE)) |cr| {
        const index_val = cr.mapGetInt(PatchKey.INDEX) orelse return error.InvalidVector;
        op.children_remove = .{ .index = try narrow(u32, index_val) };
    }
    if (v.mapGetInt(PatchKey.CHILDREN_MOVE)) |cm| {
        const from_val = cm.mapGetInt(PatchKey.FROM) orelse return error.InvalidVector;
        const to_val = cm.mapGetInt(PatchKey.TO) orelse return error.InvalidVector;
        op.children_move = .{ .from = try narrow(u32, from_val), .to = try narrow(u32, to_val) };
    }
    if (v.mapGetInt(PatchKey.TRANSITION)) |tv| op.transition_ref = try narrow(u32, tv);

    return op;
}

fn decodeInputEvent(v: Value) EncodingError!types.InputEvent {
    const kind_val = v.mapGetInt(1) orelse return error.InvalidVector;
    const kind = inputKindFromString(try kind_val.asString()) orelse return error.InvalidVector;
    var e = types.InputEvent{ .kind = kind };
    if (v.mapGetInt(0)) |tv| e.target = try narrow(u32, tv);
    if (v.mapGetInt(2)) |kv| e.key_name = try kv.asString();
    if (v.mapGetInt(3)) |vv| e.value = try vv.asString();
    if (v.mapGetInt(4)) |xv| e.x = @floatCast(try xv.asF64());
    if (v.mapGetInt(5)) |yv| e.y = @floatCast(try yv.asF64());
    if (v.mapGetInt(6)) |bv| e.button = try narrow(u32, bv);
    if (v.mapGetInt(7)) |av| e.action = try av.asString();
    if (v.mapGetInt(8)) |stv| e.scroll_top = @floatCast(try stv.asF64());
    if (v.mapGetInt(9)) |slv| e.scroll_left = @floatCast(try slv.asF64());
    return e;
}

fn decodeSchemaColumn(v: Value) EncodingError!types.SchemaColumn {
    const id_val = v.mapGetInt(SchemaKey.ID) orelse return error.InvalidVector;
    const name_val = v.mapGetInt(SchemaKey.NAME) orelse return error.InvalidVector;
    const type_val = v.mapGetInt(SchemaKey.TYPE) orelse return error.InvalidVector;
    const col_type = columnTypeFromString(try type_val.asString()) orelse return error.InvalidVector;
    var c = types.SchemaColumn{
        .id = try narrow(u32, id_val),
        .name = try name_val.asString(),
        .col_type = col_type,
    };
    if (v.mapGetInt(SchemaKey.UNIT)) |uv| c.unit = try uv.asString();
    if (v.mapGetInt(SchemaKey.FORMAT)) |fv| c.format = try fv.asString();
    return c;
}

fn decodeDataValue(v: Value) EncodingError!types.DataValue {
    return switch (v) {
        .string => |s| .{ .string = s },
        .uint => |u| .{ .uint = u },
        .negint => |n| .{ .int = n },
        .float => |f| .{ .float = f },
        .boolean => |b| .{ .boolean = b },
        .null_val => .{ .null_val = {} },
        else => error.InvalidVector,
    };
}

const DecodedDataRow = struct { row: types.DataRow, keys: ?[]const []const u8 };

/// A DATA row is either a positional array (`keys == null`) or a
/// string-keyed dict (CBOR map — see the golden vector's data-dict-row:
/// `{id, name, ahead, behind}`), mirroring the TS reference's
/// `DataMessage.row: unknown[] | Record<string, unknown>`. Field names for
/// a dict row are returned alongside the row (see
/// `types.DataMessage.row_keys`'s doc comment for why they live in a
/// side array rather than widening `DataRow` itself).
fn decodeDataRow(a: Allocator, v: Value) EncodingError!DecodedDataRow {
    return switch (v) {
        .array => |arr| blk: {
            const row = try a.alloc(types.DataValue, arr.len);
            for (arr, 0..) |item, i| row[i] = try decodeDataValue(item);
            break :blk .{ .row = row, .keys = null };
        },
        .map => |entries| blk: {
            const row = try a.alloc(types.DataValue, entries.len);
            const keys = try a.alloc([]const u8, entries.len);
            for (entries, 0..) |e, i| {
                row[i] = try decodeDataValue(e.value);
                keys[i] = switch (e.key) {
                    .str => |s| s,
                    .int => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
                };
            }
            break :blk .{ .row = row, .keys = keys };
        },
        else => error.InvalidVector,
    };
}

fn decodeEnv(a: Allocator, v: Value) EncodingError!types.EnvInfo {
    var env = types.EnvInfo{};
    if (v.mapGetInt(EnvKey.VIEWPORT_VERSION)) |vv| env.viewport_version = try narrow(u32, vv);
    if (v.mapGetInt(EnvKey.SIZE_UNIT)) |vv| env.size_unit = try vv.asString();
    if (v.mapGetInt(EnvKey.DISPLAY_WIDTH)) |vv| env.display_width = try narrow(u32, vv);
    if (v.mapGetInt(EnvKey.DISPLAY_HEIGHT)) |vv| env.display_height = try narrow(u32, vv);
    if (v.mapGetInt(EnvKey.PIXEL_DENSITY)) |vv| env.pixel_density = @floatCast(try vv.asF64());
    if (v.mapGetInt(EnvKey.PHYSICAL_WIDTH_MM)) |vv| env.physical_width_mm = @floatCast(try vv.asF64());
    if (v.mapGetInt(EnvKey.PHYSICAL_HEIGHT_MM)) |vv| env.physical_height_mm = @floatCast(try vv.asF64());
    if (v.mapGetInt(EnvKey.GPU)) |vv| env.gpu = try vv.asBool();
    if (v.mapGetInt(EnvKey.GPU_API)) |vv| env.gpu_api = try vv.asString();
    if (v.mapGetInt(EnvKey.COLOR_DEPTH)) |vv| env.color_depth = try narrow(u32, vv);
    if (v.mapGetInt(EnvKey.VIDEO_DECODE)) |vv| {
        const arr = try expectArr(vv);
        const items = try a.alloc([]const u8, arr.len);
        for (arr, 0..) |item, i| items[i] = try item.asString();
        env.video_decode = items;
    }
    if (v.mapGetInt(EnvKey.REMOTE)) |vv| env.remote = try vv.asBool();
    if (v.mapGetInt(EnvKey.LATENCY_MS)) |vv| env.latency_ms = @floatCast(try vv.asF64());
    if (v.mapGetInt(EnvKey.TEXT_METRICS)) |vv| env.text_metrics = types.TextMetrics.fromString(try vv.asString());
    return env;
}

// ── Tests ────────────────────────────────────────────────────────────

test "encodeWireFrame/decodeWireFrame round trip through FrameReader" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const msg = WireMessage{ .define = .{
        .slot = 300,
        .value = .{ .cell = .{ .number = 42 } },
    } };

    const frame_bytes = try encodeWireFrame(arena, msg, 0xdeadbeef, 7);

    // Direct decode (no streaming).
    const direct = try decodeWireFrame(arena, frame_bytes);
    try std.testing.expectEqual(types.MessageType.define, direct.header.msg_type);
    try std.testing.expectEqual(@as(u64, 0xdeadbeef), direct.header.session);
    try std.testing.expectEqual(@as(u64, 7), direct.header.seq);
    try std.testing.expectEqual(@as(u32, 300), direct.message.define.slot);
    try std.testing.expectEqual(@as(f64, 42), direct.message.define.value.cell.number);

    // Streamed through FrameReader, split mid-header to exercise buffering
    // (same pattern as core/golden.zig's "golden frames" test).
    var reader = wire.FrameReader.init(allocator);
    defer reader.deinit();

    const split = 5;
    {
        var frames = try reader.feed(frame_bytes[0..split]);
        defer frames.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), frames.items.len);
    }
    {
        var frames = try reader.feed(frame_bytes[split..]);
        defer {
            for (frames.items) |f| allocator.free(@constCast(f.payload));
            frames.deinit(allocator);
        }
        try std.testing.expectEqual(@as(usize, 1), frames.items.len);
        const decoded = try decodeMessage(arena, frames.items[0].payload);
        try std.testing.expectEqual(@as(u32, 300), decoded.define.slot);
        try std.testing.expectEqual(@as(f64, 42), decoded.define.value.cell.number);
    }
}

test "WireMessage.asProtocolMessage / fromProtocolMessage" {
    const msg = WireMessage{ .env = .{ .env_info = .{} } };
    const proto = msg.asProtocolMessage().?;
    try std.testing.expectEqual(types.MessageType.env, proto.messageType());

    const back = WireMessage.fromProtocolMessage(proto);
    try std.testing.expectEqual(types.MessageType.env, back.messageType());

    // ERROR/UPDATE have no ProtocolMessage representation (see this file's
    // header comment on why: viewer.zig's exhaustive switch is out of
    // ownership scope, so ProtocolMessage itself was not widened).
    const err_msg = WireMessage{ .error_msg = .{ .code = "x", .message = "y" } };
    try std.testing.expect(err_msg.asProtocolMessage() == null);
}

test "damaged frames are refused without a crash" {
    var random = std.Random.DefaultPrng.init(7);
    const r = random.random();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var kids = [_]types.VNode{.{ .id = 2, .node_type = .text, .props = .{
        .runs = &.{.{ .text = "a", .weight = .semibold }},
        .rules = &.{.{ .axis = .height, .source = .{ .height_of = 1 } }},
        .range = .{ .value = 3, .split = .{ .track = 1, .stacked = true } },
        .collection = .{ .rows = 9, .sort = .ascending },
    }, .children = &.{} }};
    const good = try a.dupe(u8, try encodeMessage(a, .{ .tree = .{ .root = .{ .id = 1, .node_type = .box, .props = .{
        .padding = .{ .axis = .{ 1, 2 } },
        .border = .{ .width = .{ .sides = .{ 0, 0, 1, 0 } }, .color = .{ .slot = 4 } },
        .picture = .{ .icon = .check },
    }, .children = &kids } } }));
    _ = try decodeMessage(a, good);
    var one = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer one.deinit();
    for (0..20_000) |_| {
        _ = one.reset(.retain_capacity);
        const bytes = try one.allocator().dupe(u8, good);
        for (0..r.intRangeAtMost(usize, 1, 4)) |_| bytes[r.uintLessThan(usize, bytes.len)] = r.int(u8);
        const end = if (r.boolean()) bytes.len else r.uintLessThan(usize, bytes.len);
        const got = decodeMessage(one.allocator(), bytes[0..end]) catch continue;
        // What is accepted can be sent on.
        _ = encodeMessage(one.allocator(), got) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {},
        };
    }
    const deep = [_]u8{0x81} ** 100_000;
    try std.testing.expectError(error.TooDeep, decodeMessage(one.allocator(), &deep));
    const long = [_]u8{ 0x82, 0x03, 0x9b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };
    try std.testing.expectError(error.Truncated, decodeMessage(one.allocator(), &long));
}
