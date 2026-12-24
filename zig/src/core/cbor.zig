// cbor.zig — RFC 8949 CBOR encoder/decoder for the Viewport canonical wire
// format's needs.
//
// This is not a general-purpose CBOR library: it implements exactly the
// subset the canonical encoding (encoding.zig) uses, encoded so that it is
// byte-for-byte compatible with `cborg`'s default `encode()` behavior (the
// TypeScript reference — see ../../../src/protocol/encoding.ts), which is
// the cross-language contract pinned by ../../../tests/golden/payloads.json.
//
// Two things make cborg's default encode() "canonical" (RFC 8949 §4.2.1
// deterministic encoding), and both are load-bearing for byte-exact
// round-trips against the golden corpus:
//
//   1. **Map keys are always sorted** on encode, by:
//        - major type (uint=0 < negint=1 < bytes=2 < string=3 < array=4 <
//          map=5 < tag=6 < float/simple=7), then
//        - within the same major type: uint/negint compare by numeric
//          value; strings/bytes compare by (encoded-byte-length, then
//          bytewise lexical) — shorter always sorts first regardless of
//          content.
//      (Verified against node_modules/cborg/lib/encode.js's `mapSorter` /
//      `compareTokens` implementations.)
//
//   2. **Floats use the smallest exact round-tripping width**: cborg's
//      `encodeFloat` (float64: false, the default) tries float16, then
//      float32, then float64, taking the first one whose decoded value
//      equals the original float bit-for-bit. Integers (JS
//      `Number.isInteger` and safe) are never floats at all — they encode
//      as uint/negint regardless of how they're written in source (e.g.
//      `2.0` in JSON is an integer 2, encoded as `0x02`, not a float).
//
// This module exposes a generic `Value` tagged union (the CBOR data model)
// plus `encodeValue`/`decodeValue`. encoding.zig builds `Value` trees for
// each ProtocolMessage shape and calls these; it does not touch wire bytes
// directly.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const CborError = error{
    TooDeep,
    InvalidCbor,
    UnexpectedType,
    UnsupportedValue,
    Truncated,
    OutOfMemory,
    IntegerOverflow,
};

// ── Value: the CBOR data model ─────────────────────────────────────
//
// A map is represented as an ordered list of (key, value) pairs — key
// order does not matter for encode (encodeValue sorts canonically), but
// decode preserves wire order for anything that inspects it before the
// canonical re-sort (nothing currently does; re-encoding always re-sorts).
//
// Map keys may be integers or strings (the protocol never uses byte-string
// or float/bool/array/map keys), modeled as a small union rather than a
// full recursive Value to keep map lookups cheap and total.

pub const MapKey = union(enum) {
    int: i64,
    str: []const u8,

    pub fn eqlInt(self: MapKey, n: i64) bool {
        return switch (self) {
            .int => |v| v == n,
            .str => false,
        };
    }
};

pub const Entry = struct {
    key: MapKey,
    value: Value,
};

pub const Value = union(enum) {
    uint: u64,
    negint: i64, // always < 0; magnitude encoded as -1-n per CBOR major type 1
    float: f64,
    bytes: []const u8,
    string: []const u8,
    array: []const Value,
    map: []const Entry,
    boolean: bool,
    null_val: void,

    pub fn int(n: i64) Value {
        return if (n >= 0) .{ .uint = @intCast(n) } else .{ .negint = n };
    }

    /// Build a Value from an f64 the way cborg's `number` type encoder
    /// classifies a JS number (see is.js / encode.js's typeEncoders.number):
    /// an integer within the f64-safe-integer range (|n| <= 2^53-1) encodes
    /// as uint/negint; anything else (has a fractional part, is NaN/Inf, or
    /// is "integer-valued" but too large to round-trip through f64 safely)
    /// encodes as a float. This is the right constructor for any numeric
    /// NodeProps/EnvInfo/etc. field, since the TS reference types those
    /// fields as plain `number` with no int/float distinction of its own —
    /// `gap: 4` and `opacity: 0.9` are both just `number`, and cborg alone
    /// decides the wire representation from the runtime value.
    pub fn num(n: f64) Value {
        const safe_max: f64 = 9007199254740991.0; // 2^53 - 1
        if (@trunc(n) == n and !std.math.isNan(n) and !std.math.isInf(n) and @abs(n) <= safe_max) {
            const i: i64 = @intFromFloat(n);
            return Value.int(i);
        }
        return .{ .float = n };
    }

    /// Deep-free a decoded Value tree. Only needed for values produced by
    /// `decodeValue`, which allocates strings/bytes/arrays/maps out of the
    /// given allocator. Values built by hand from string literals for
    /// encoding should not be passed here (the caller owns those).
    pub fn deinit(self: Value, allocator: Allocator) void {
        switch (self) {
            .bytes => |b| allocator.free(b),
            .string => |s| allocator.free(s),
            .array => |arr| {
                for (arr) |v| v.deinit(allocator);
                allocator.free(arr);
            },
            .map => |entries| {
                for (entries) |e| {
                    switch (e.key) {
                        .str => |s| allocator.free(s),
                        .int => {},
                    }
                    e.value.deinit(allocator);
                }
                allocator.free(entries);
            },
            .uint, .negint, .float, .boolean, .null_val => {},
        }
    }

    // ── Convenience accessors for decode-side consumption ───────────

    pub fn asI64(self: Value) CborError!i64 {
        return switch (self) {
            .uint => |v| if (v <= @as(u64, @intCast(std.math.maxInt(i64)))) @intCast(v) else error.IntegerOverflow,
            .negint => |v| v,
            else => error.UnexpectedType,
        };
    }

    pub fn asU64(self: Value) CborError!u64 {
        return switch (self) {
            .uint => |v| v,
            else => error.UnexpectedType,
        };
    }

    pub fn asF64(self: Value) CborError!f64 {
        return switch (self) {
            .float => |v| v,
            .uint => |v| @floatFromInt(v),
            .negint => |v| @floatFromInt(v),
            else => error.UnexpectedType,
        };
    }

    pub fn asBool(self: Value) CborError!bool {
        return switch (self) {
            .boolean => |v| v,
            else => error.UnexpectedType,
        };
    }

    pub fn asString(self: Value) CborError![]const u8 {
        return switch (self) {
            .string => |s| s,
            else => error.UnexpectedType,
        };
    }

    pub fn asBytes(self: Value) CborError![]const u8 {
        return switch (self) {
            .bytes => |b| b,
            else => error.UnexpectedType,
        };
    }

    pub fn asArray(self: Value) CborError![]const Value {
        return switch (self) {
            .array => |a| a,
            else => error.UnexpectedType,
        };
    }

    pub fn asMap(self: Value) CborError![]const Entry {
        return switch (self) {
            .map => |m| m,
            else => error.UnexpectedType,
        };
    }

    pub fn isNull(self: Value) bool {
        return self == .null_val;
    }

    /// Look up an integer key in a `.map` value. Returns null if absent or
    /// if self is not a map.
    pub fn mapGetInt(self: Value, key: i64) ?Value {
        const entries = switch (self) {
            .map => |m| m,
            else => return null,
        };
        for (entries) |e| {
            if (e.key.eqlInt(key)) return e.value;
        }
        return null;
    }

    /// Look up a string key in a `.map` value.
    pub fn mapGetStr(self: Value, key: []const u8) ?Value {
        const entries = switch (self) {
            .map => |m| m,
            else => return null,
        };
        for (entries) |e| {
            switch (e.key) {
                .str => |s| if (std.mem.eql(u8, s, key)) return e.value,
                .int => {},
            }
        }
        return null;
    }
};

// ── Major types ─────────────────────────────────────────────────────

const Major = struct {
    const uint: u8 = 0;
    const negint: u8 = 1;
    const bytes: u8 = 2;
    const string: u8 = 3;
    const array: u8 = 4;
    const map: u8 = 5;
    const tag: u8 = 6;
    const simple: u8 = 7;
};

// ── Encoding ─────────────────────────────────────────────────────────

/// Encode a `Value` to canonical CBOR bytes (matching cborg's default
/// `encode()`). Caller owns the returned slice.
pub fn encodeValue(allocator: Allocator, value: Value) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try writeValue(allocator, &out, value);
    return out.toOwnedSlice(allocator);
}

fn writeHead(allocator: Allocator, out: *std.ArrayList(u8), major: u8, arg: u64) Allocator.Error!void {
    const m = major << 5;
    if (arg < 24) {
        try out.append(allocator, m | @as(u8, @intCast(arg)));
    } else if (arg < 256) {
        try out.append(allocator, m | 24);
        try out.append(allocator, @intCast(arg));
    } else if (arg < 65536) {
        try out.append(allocator, m | 25);
        var buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &buf, @intCast(arg), .big);
        try out.appendSlice(allocator, &buf);
    } else if (arg < 4294967296) {
        try out.append(allocator, m | 26);
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, @intCast(arg), .big);
        try out.appendSlice(allocator, &buf);
    } else {
        try out.append(allocator, m | 27);
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, arg, .big);
        try out.appendSlice(allocator, &buf);
    }
}

fn writeValue(allocator: Allocator, out: *std.ArrayList(u8), value: Value) Allocator.Error!void {
    switch (value) {
        .uint => |v| try writeHead(allocator, out, Major.uint, v),
        .negint => |v| {
            // CBOR negint encodes magnitude = -1 - v (v < 0), as an unsigned arg.
            const mag: u64 = @intCast(-1 - @as(i128, v));
            try writeHead(allocator, out, Major.negint, mag);
        },
        .float => |v| try writeFloat(allocator, out, v),
        .bytes => |b| {
            try writeHead(allocator, out, Major.bytes, b.len);
            try out.appendSlice(allocator, b);
        },
        .string => |s| {
            try writeHead(allocator, out, Major.string, s.len);
            try out.appendSlice(allocator, s);
        },
        .array => |arr| {
            try writeHead(allocator, out, Major.array, arr.len);
            for (arr) |v| try writeValue(allocator, out, v);
        },
        .map => |entries| try writeMap(allocator, out, entries),
        .boolean => |v| try out.append(allocator, if (v) 0xf5 else 0xf4),
        .null_val => try out.append(allocator, 0xf6),
    }
}

/// Canonical float encoding: smallest of float16/float32/float64 that
/// round-trips the value exactly (matches cborg's encodeFloat with
/// `float64: false`, the default used by `encode()`).
fn writeFloat(allocator: Allocator, out: *std.ArrayList(u8), v: f64) Allocator.Error!void {
    // float16 attempt
    if (f64FitsF16Exactly(v)) {
        const half = f64ToF16Bits(v);
        try out.append(allocator, (Major.simple << 5) | 25);
        var buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &buf, half, .big);
        try out.appendSlice(allocator, &buf);
        return;
    }
    // float32 attempt
    const f32v: f32 = @floatCast(v);
    if (@as(f64, @floatCast(f32v)) == v) {
        try out.append(allocator, (Major.simple << 5) | 26);
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, @bitCast(f32v), .big);
        try out.appendSlice(allocator, &buf);
        return;
    }
    // float64 fallback
    try out.append(allocator, (Major.simple << 5) | 27);
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, @bitCast(v), .big);
    try out.appendSlice(allocator, &buf);
}

/// Whether `v` round-trips exactly through IEEE754 binary16, mirroring
/// cborg's approach of "encode then decode and compare" rather than a
/// closed-form range check (NaN also counts as fitting, but the protocol
/// never emits NaN so that path is untested here).
fn f64FitsF16Exactly(v: f64) bool {
    if (std.math.isNan(v)) return true;
    const half = f64ToF16Bits(v);
    const back = f16BitsToF64(half);
    return back == v;
}

fn f64ToF16Bits(v: f64) u16 {
    if (v == std.math.inf(f64)) return 0x7c00;
    if (v == -std.math.inf(f64)) return 0xfc00;
    if (std.math.isNan(v)) return 0x7e00;

    // Match cborg's approach: round v to f32 first, then narrow the f32
    // bit pattern to f16 (see 7float.js encodeFloat16 — it view-casts a
    // Float32Array through a DataView, i.e. narrows from the f32
    // representation, not directly from f64).
    const f32v: f32 = @floatCast(v);
    const bits32: u32 = @bitCast(f32v);
    const sign: u32 = (bits32 >> 16) & 0x8000;
    const exponent: i32 = @intCast((bits32 >> 23) & 0xff);
    const mantissa: u32 = bits32 & 0x7fffff;

    if (exponent == 0xff) {
        // Inf/NaN from the f32 narrowing (shouldn't normally hit given the
        // isNan/isInf guards above, but mirror cborg's defensive branch).
        return @intCast(sign | 0x7c00);
    }
    if (exponent == 0) {
        // Zero or subnormal f32 — treat as zero (matches cborg's comment
        // that this path is effectively unreachable from JS number input).
        return @intCast(sign | (mantissa >> 13));
    }

    const logical_exponent = exponent - 127;
    if (logical_exponent < -24) {
        return @intCast(sign);
    } else if (logical_exponent < -14) {
        const shift: u5 = @intCast(24 + logical_exponent);
        return @intCast(sign | (@as(u32, 1) << shift));
    } else {
        const biased: u32 = @intCast(logical_exponent + 15);
        return @intCast(sign | (biased << 10) | (mantissa >> 13));
    }
}

fn f16BitsToF64(half: u16) f64 {
    if (half == 0x7c00) return std.math.inf(f64);
    if (half == 0xfc00) return -std.math.inf(f64);
    if (half == 0x7e00) return std.math.nan(f64);

    const exp: u32 = (half >> 10) & 0x1f;
    const mant: u32 = half & 0x3ff;
    var val: f64 = undefined;
    if (exp == 0) {
        val = @as(f64, @floatFromInt(mant)) * std.math.pow(f64, 2, -24);
    } else if (exp != 31) {
        val = @as(f64, @floatFromInt(mant + 1024)) * std.math.pow(f64, 2, @as(f64, @floatFromInt(@as(i32, @intCast(exp)) - 25)));
    } else {
        val = if (mant == 0) std.math.inf(f64) else std.math.nan(f64);
    }
    return if ((half & 0x8000) != 0) -val else val;
}

// ── Canonical map key ordering ──────────────────────────────────────
//
// Mirrors cborg's `mapSorter`: compare by major type first (uint=0 <
// negint=1 < string=3, the only key kinds this protocol uses), then within
// the same major type: uint/negint by numeric value; string by (encoded
// UTF-8 byte length, then bytewise lexical).

fn keyMajor(key: MapKey) u8 {
    return switch (key) {
        .int => |v| if (v >= 0) Major.uint else Major.negint,
        .str => Major.string,
    };
}

fn writeMap(allocator: Allocator, out: *std.ArrayList(u8), entries: []const Entry) Allocator.Error!void {
    const sorted = try allocator.dupe(Entry, entries);
    defer allocator.free(sorted);
    std.mem.sort(Entry, sorted, {}, sortLess);

    try writeHead(allocator, out, Major.map, sorted.len);
    for (sorted) |e| {
        switch (e.key) {
            .int => |n| try writeValue(allocator, out, Value.int(n)),
            .str => |s| try writeValue(allocator, out, .{ .string = s }),
        }
        try writeValue(allocator, out, e.value);
    }
}

fn sortLess(_: void, a: Entry, b: Entry) bool {
    return sortCompare(a.key, b.key) == .lt;
}

fn sortCompare(a: MapKey, b: MapKey) std.math.Order {
    const ma = keyMajor(a);
    const mb = keyMajor(b);
    if (ma != mb) return std.math.order(ma, mb);
    return switch (a) {
        .int => |av| std.math.order(av, b.int),
        .str => |as| blk: {
            const bs = b.str;
            if (as.len != bs.len) break :blk std.math.order(as.len, bs.len);
            break :blk std.mem.order(u8, as, bs);
        },
    };
}

// ── Decoding ─────────────────────────────────────────────────────────

/// Two levels for each element inside another, so 128 of those.
const MAX_DEPTH = 256;

const Decoder = struct {
    data: []const u8,
    pos: usize = 0,
    allocator: Allocator,
    depth: usize = 0,

    fn byte(self: *Decoder) CborError!u8 {
        if (self.pos >= self.data.len) return error.Truncated;
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }

    fn take(self: *Decoder, n: usize) CborError![]const u8 {
        if (n > self.data.len - self.pos) return error.Truncated;
        const s = self.data[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }

    /// Read the argument (length/value) following a major-type byte, given
    /// its low 5 bits ("additional information").
    fn readArg(self: *Decoder, ai: u8) CborError!u64 {
        if (ai < 24) return ai;
        return switch (ai) {
            24 => try self.byte(),
            25 => std.mem.readInt(u16, (try self.take(2))[0..2], .big),
            26 => std.mem.readInt(u32, (try self.take(4))[0..4], .big),
            27 => std.mem.readInt(u64, (try self.take(8))[0..8], .big),
            else => error.InvalidCbor, // indefinite-length (31) or reserved: unsupported
        };
    }

    /// How many bytes or items follow. Each takes at least `size` bytes, so a
    /// false count fails here instead of reserving memory for it.
    fn count(self: *Decoder, ai: u8, size: usize) CborError!usize {
        const n = try self.readArg(ai);
        if (n > (self.data.len - self.pos) / size) return error.Truncated;
        return @intCast(n);
    }

    fn readValue(self: *Decoder) CborError!Value {
        if (self.depth == MAX_DEPTH) return error.TooDeep;
        self.depth += 1;
        defer self.depth -= 1;
        const head = try self.byte();
        const major = head >> 5;
        const ai = head & 0x1f;

        return switch (major) {
            Major.uint => .{ .uint = try self.readArg(ai) },
            Major.negint => blk: {
                const mag = try self.readArg(ai);
                if (mag > @as(u64, @intCast(std.math.maxInt(i64)))) return error.IntegerOverflow;
                const magi: i64 = @intCast(mag);
                break :blk .{ .negint = -1 - magi };
            },
            Major.bytes => blk: {
                const raw = try self.take(try self.count(ai, 1));
                break :blk .{ .bytes = try self.allocator.dupe(u8, raw) };
            },
            Major.string => blk: {
                const raw = try self.take(try self.count(ai, 1));
                break :blk .{ .string = try self.allocator.dupe(u8, raw) };
            },
            Major.array => blk: {
                const len = try self.count(ai, 1);
                const arr = try self.allocator.alloc(Value, len);
                var built: usize = 0;
                errdefer {
                    for (arr[0..built]) |v| v.deinit(self.allocator);
                    self.allocator.free(arr);
                }
                for (0..len) |i| {
                    arr[i] = try self.readValue();
                    built += 1;
                }
                break :blk .{ .array = arr };
            },
            Major.map => blk: {
                const len = try self.count(ai, 2);
                const entries = try self.allocator.alloc(Entry, len);
                var built: usize = 0;
                errdefer {
                    for (entries[0..built]) |e| {
                        switch (e.key) {
                            .str => |s| self.allocator.free(s),
                            .int => {},
                        }
                        e.value.deinit(self.allocator);
                    }
                    self.allocator.free(entries);
                }
                for (0..len) |i| {
                    const key_val = try self.readValue();
                    const key: MapKey = switch (key_val) {
                        .uint => |v| .{ .int = std.math.cast(i64, v) orelse return error.IntegerOverflow },
                        .negint => |v| .{ .int = v },
                        .string => |s| .{ .str = s },
                        else => return error.UnsupportedValue, // protocol never uses other key kinds
                    };
                    const value = try self.readValue();
                    entries[i] = .{ .key = key, .value = value };
                    built += 1;
                }
                break :blk .{ .map = entries };
            },
            Major.tag => blk: {
                // Tags are unused by the protocol; skip the tag number and
                // decode (and return) the tagged value itself.
                _ = try self.readArg(ai);
                break :blk try self.readValue();
            },
            Major.simple => switch (ai) {
                20 => .{ .boolean = false },
                21 => .{ .boolean = true },
                22 => .null_val,
                23 => .null_val, // undefined: treated as null (protocol never distinguishes)
                25 => .{ .float = f16BitsToF64(std.mem.readInt(u16, (try self.take(2))[0..2], .big)) },
                26 => .{ .float = @floatCast(@as(f32, @bitCast(std.mem.readInt(u32, (try self.take(4))[0..4], .big)))) },
                27 => .{ .float = @bitCast(std.mem.readInt(u64, (try self.take(8))[0..8], .big)) },
                else => error.InvalidCbor,
            },
            else => error.InvalidCbor,
        };
    }
};

/// Decode one CBOR value from the start of `data`. Returns the value and
/// leftover unread bytes are ignored (callers decode exactly one top-level
/// tuple per message payload). All strings/bytes/arrays/maps in the
/// returned tree are allocated via `allocator` — free with `Value.deinit`.
pub fn decodeValue(allocator: Allocator, data: []const u8) CborError!Value {
    var dec = Decoder{ .data = data, .allocator = allocator };
    return dec.readValue();
}

// ── Tests ────────────────────────────────────────────────────────────

test "encode small uint" {
    const allocator = std.testing.allocator;
    const bytes = try encodeValue(allocator, .{ .uint = 3 });
    defer allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, &.{0x03}, bytes);
}

test "encode negint" {
    const allocator = std.testing.allocator;
    const bytes = try encodeValue(allocator, Value.int(-1));
    defer allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, &.{0x20}, bytes);
}

test "encode string" {
    const allocator = std.testing.allocator;
    const bytes = try encodeValue(allocator, .{ .string = "box" });
    defer allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, &.{ 0x63, 'b', 'o', 'x' }, bytes);
}

test "encode float smallest exact form" {
    const allocator = std.testing.allocator;
    // 0.5 round-trips through float16 -> fb9000 (0xf9 major/minor, 0x38 0x00 half bits)
    const bytes = try encodeValue(allocator, .{ .float = 0.5 });
    defer allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 3), bytes.len);
    try std.testing.expectEqual(@as(u8, 0xf9), bytes[0]);
}

test "encode float requiring float64 (0.9)" {
    const allocator = std.testing.allocator;
    const bytes = try encodeValue(allocator, .{ .float = 0.9 });
    defer allocator.free(bytes);
    // From the golden vector: fb3feccccccccccccd
    try std.testing.expectEqualSlices(u8, &.{ 0xfb, 0x3f, 0xec, 0xcc, 0xcc, 0xcc, 0xcc, 0xcc, 0xcd }, bytes);
}

test "encode float requiring float64 (0.1 mix arg)" {
    const allocator = std.testing.allocator;
    const bytes = try encodeValue(allocator, .{ .float = 0.1 });
    defer allocator.free(bytes);
    // From the golden vector: fb3fb999999999999a
    try std.testing.expectEqualSlices(u8, &.{ 0xfb, 0x3f, 0xb9, 0x99, 0x99, 0x99, 0x99, 0x99, 0x9a }, bytes);
}

test "map keys sort by major type then length then lexical" {
    const allocator = std.testing.allocator;
    const entries = [_]Entry{
        .{ .key = .{ .str = "style" }, .value = .{ .string = "solid" } },
        .{ .key = .{ .str = "width" }, .value = .{ .uint = 1 } },
        .{ .key = .{ .str = "color" }, .value = .{ .string = "#333333" } },
    };
    const bytes = try encodeValue(allocator, .{ .map = &entries });
    defer allocator.free(bytes);
    // Expect key order: color, style, width (all length 5, lexical order).
    // Decode back and check key order + values rather than hand-deriving
    // the expected hex (error-prone) — golden.zig/encoding.zig's own tests
    // check byte-exactness against the real corpus.
    const decoded = try decodeValue(allocator, bytes);
    defer decoded.deinit(allocator);
    const m = try decoded.asMap();
    try std.testing.expectEqual(@as(usize, 3), m.len);
    try std.testing.expectEqualStrings("color", m[0].key.str);
    try std.testing.expectEqualStrings("style", m[1].key.str);
    try std.testing.expectEqualStrings("width", m[2].key.str);
}

test "decode roundtrip: array of mixed types" {
    const allocator = std.testing.allocator;
    const entries = [_]Entry{
        .{ .key = .{ .int = 0 }, .value = .{ .uint = 1 } },
        .{ .key = .{ .int = 1 }, .value = .{ .string = "box" } },
    };
    const arr = [_]Value{ .{ .uint = 3 }, .{ .map = &entries } };
    const bytes = try encodeValue(allocator, .{ .array = &arr });
    defer allocator.free(bytes);

    const decoded = try decodeValue(allocator, bytes);
    defer decoded.deinit(allocator);
    const top = try decoded.asArray();
    try std.testing.expectEqual(@as(usize, 2), top.len);
    try std.testing.expectEqual(@as(u64, 3), try top[0].asU64());
    const inner_map = try top[1].asMap();
    try std.testing.expectEqual(@as(i64, 1), try inner_map[0].value.asI64());
    try std.testing.expectEqualStrings("box", try inner_map[1].value.asString());
}

test "decode negative integer" {
    const allocator = std.testing.allocator;
    const bytes = try encodeValue(allocator, Value.int(-300));
    defer allocator.free(bytes);
    const decoded = try decodeValue(allocator, bytes);
    try std.testing.expectEqual(@as(i64, -300), try decoded.asI64());
}

test "decode bool and null" {
    const allocator = std.testing.allocator;
    {
        const bytes = try encodeValue(allocator, .{ .boolean = true });
        defer allocator.free(bytes);
        const decoded = try decodeValue(allocator, bytes);
        try std.testing.expect(try decoded.asBool());
    }
    {
        const bytes = try encodeValue(allocator, .null_val);
        defer allocator.free(bytes);
        const decoded = try decodeValue(allocator, bytes);
        try std.testing.expect(decoded.isNull());
    }
}
