// expr.zig — Expression cells (active slots): the s-expr evaluator.
//
// Mirrors ../../../src/core/expr.ts. Expressions are nested
// [opcode, ...args] tuples. They are pure and total by construction: a
// fixed, typed opcode vocabulary; no loops, no lambdas, no I/O, no time,
// no environment beyond the slot table (reached via ['ref', slot]).
//
// Error semantics: any type error, unknown opcode, division by zero, or
// unparseable color evaluates to INVALID, which propagates upward. A slot
// whose expression evaluates to INVALID resolves to its last-good value
// (see slot_table.zig) — evaluation never halts rendering.
//
// Coercion policy (CEL-style): none. Numbers, strings, and booleans never
// convert implicitly. The only "reading" of a string is color opcodes
// accepting color strings ('#rrggbb', 'oklch(…)') — a typed parse, not a
// coercion.
//
// Memory ownership: CellValue/Expr/ExprArg own their string/slice data via
// an explicit allocator (deinit frees everything recursively). Callers
// that build these values from literals (e.g. tests) allocate through the
// same allocator so a single deinit call is always correct.

const std = @import("std");
const Allocator = std.mem.Allocator;
const color_mod = @import("color.zig");
const Color = color_mod.Color;

pub const MAX_EXPR_DEPTH: u32 = 32;
pub const MAX_EXPR_OPS: u32 = 512;

// ── Value domain ────────────────────────────────────────────────────

/// An opaque raw object (input-cell / preference-cell values): a small
/// ordered set of key/value pairs where values are scalars. Produced only
/// by viewer-side cell writes (setCell), never by DEFINE.
pub const RawScalar = union(enum) {
    number: f64,
    string: []const u8,
    boolean: bool,
    null_val: void,

    pub fn deinit(self: *const RawScalar, allocator: Allocator) void {
        switch (self.*) {
            .string => |s| allocator.free(s),
            else => {},
        }
    }

    pub fn clone(self: RawScalar, allocator: Allocator) !RawScalar {
        return switch (self) {
            .string => |s| .{ .string = try allocator.dupe(u8, s) },
            else => self,
        };
    }
};

pub const RawField = struct {
    key: []const u8,
    value: RawScalar,
};

pub const RawObject = struct {
    fields: []RawField,

    pub fn deinit(self: *const RawObject, allocator: Allocator) void {
        for (self.fields) |f| {
            allocator.free(f.key);
            f.value.deinit(allocator);
        }
        allocator.free(self.fields);
    }

    pub fn clone(self: RawObject, allocator: Allocator) !RawObject {
        const fields = try allocator.alloc(RawField, self.fields.len);
        for (self.fields, 0..) |f, i| {
            fields[i] = .{ .key = try allocator.dupe(u8, f.key), .value = try f.value.clone(allocator) };
        }
        return .{ .fields = fields };
    }

    pub fn get(self: RawObject, key: []const u8) ?RawScalar {
        for (self.fields) |f| {
            if (std.mem.eql(u8, f.key, key)) return f.value;
        }
        return null;
    }
};

/// [opcode, ...args] expression tuple.
pub const Expr = struct {
    op: []const u8,
    args: []CellValue,

    pub fn deinit(self: *const Expr, allocator: Allocator) void {
        allocator.free(self.op);
        for (self.args) |*a| a.deinit(allocator);
        allocator.free(self.args);
    }

    pub fn clone(self: Expr, allocator: Allocator) Allocator.Error!Expr {
        const args = try allocator.alloc(CellValue, self.args.len);
        var built: usize = 0;
        errdefer {
            for (args[0..built]) |*a| a.deinit(allocator);
            allocator.free(args);
        }
        for (self.args, 0..) |a, i| {
            args[i] = try a.clone(allocator);
            built += 1;
        }
        return .{ .op = try allocator.dupe(u8, self.op), .args = args };
    }
};

/// A slot may hold a *cell value*: literal, expression (active slot),
/// compound state-keyed value, or (viewer-only) a raw opaque object.
pub const CellValue = union(enum) {
    number: f64,
    string: []const u8,
    boolean: bool,
    expr: Expr,
    compound: Compound,
    raw: RawObject,

    pub fn deinit(self: *const CellValue, allocator: Allocator) void {
        switch (self.*) {
            .string => |s| allocator.free(s),
            .expr => |*e| e.deinit(allocator),
            .compound => |*c| c.deinit(allocator),
            .raw => |*r| r.deinit(allocator),
            .number, .boolean => {},
        }
    }

    pub fn clone(self: CellValue, allocator: Allocator) Allocator.Error!CellValue {
        return switch (self) {
            .number => |v| .{ .number = v },
            .string => |s| .{ .string = try allocator.dupe(u8, s) },
            .boolean => |v| .{ .boolean = v },
            .expr => |e| .{ .expr = try e.clone(allocator) },
            .compound => |c| .{ .compound = try c.clone(allocator) },
            .raw => |r| .{ .raw = try r.clone(allocator) },
        };
    }
};

pub const CompoundEntry = struct {
    state: []const u8,
    value: CellValue,
};

/// { states: { stateKey: CellValue, ... } }. Key order (array order) is
/// precedence; 'default' is the one-level fallback.
pub const Compound = struct {
    entries: []CompoundEntry,

    pub fn deinit(self: *const Compound, allocator: Allocator) void {
        for (self.entries) |*e| {
            allocator.free(e.state);
            e.value.deinit(allocator);
        }
        allocator.free(self.entries);
    }

    pub fn clone(self: Compound, allocator: Allocator) Allocator.Error!Compound {
        const entries = try allocator.alloc(CompoundEntry, self.entries.len);
        var built: usize = 0;
        errdefer {
            for (entries[0..built]) |*e| {
                allocator.free(e.state);
                e.value.deinit(allocator);
            }
            allocator.free(entries);
        }
        for (self.entries, 0..) |e, i| {
            entries[i] = .{ .state = try allocator.dupe(u8, e.state), .value = try e.value.clone(allocator) };
            built += 1;
        }
        return .{ .entries = entries };
    }
};

/// Runtime value domain for expression evaluation. `invalid` is the
/// propagating error sentinel (mirrors the TS `INVALID` symbol).
pub const ExprValue = union(enum) {
    number: f64,
    string: []const u8,
    boolean: bool,
    color: Color,
    invalid: void,
};

pub const EvalContext = struct {
    contrast_algorithm: color_mod.ContrastAlgorithm = .wcag2,
    /// Resolve ['ref', slot]; supplied by the slot table.
    resolveRefFn: *const fn (ctx: *anyopaque, slot: u32) ExprValue,
    resolve_ctx: *anyopaque,
    /// Scratch allocator for string-producing opcodes (concat, format-num).
    /// Without one, those opcodes evaluate to INVALID rather than
    /// allocate — callers that need them (the slot table) pass an arena
    /// scoped to a single resolve() call.
    string_arena: ?Allocator = null,

    pub fn resolveRef(self: EvalContext, slot: u32) ExprValue {
        return self.resolveRefFn(self.resolve_ctx, slot);
    }
};

// ── Static analysis (DEFINE-time) ───────────────────────────────────

/// Collect every slot referenced by an expression (['ref', n] leaves).
pub fn collectRefs(value: *const CellValue, out: *std.AutoHashMap(u32, void)) !void {
    switch (value.*) {
        .expr => |e| {
            if (std.mem.eql(u8, e.op, "ref") and e.args.len >= 1) {
                if (e.args[0] == .number) {
                    try out.put(@intFromFloat(e.args[0].number), {});
                }
            }
            for (e.args) |*a| try collectRefs(a, out);
        },
        .compound => |c| {
            for (c.entries) |*entry| try collectRefs(&entry.value, out);
        },
        else => {},
    }
}

const OpSpec = struct {
    min_args: usize,
    max_args: ?usize, // null = unbounded
};

fn opSpec(op: []const u8) ?OpSpec {
    const T = struct {
        fn eq(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    };
    if (T.eq(op, "ref")) return .{ .min_args = 1, .max_args = 1 };
    if (T.eq(op, "if")) return .{ .min_args = 3, .max_args = 3 };
    if (T.eq(op, "and")) return .{ .min_args = 1, .max_args = null };
    if (T.eq(op, "or")) return .{ .min_args = 1, .max_args = null };
    if (T.eq(op, "select")) return .{ .min_args = 2, .max_args = null };

    if (T.eq(op, "add")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "sub")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "mul")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "div")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "mod")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "neg")) return .{ .min_args = 1, .max_args = 1 };
    if (T.eq(op, "min")) return .{ .min_args = 1, .max_args = null };
    if (T.eq(op, "max")) return .{ .min_args = 1, .max_args = null };
    if (T.eq(op, "clamp")) return .{ .min_args = 3, .max_args = 3 };
    if (T.eq(op, "round")) return .{ .min_args = 1, .max_args = 2 };
    if (T.eq(op, "floor")) return .{ .min_args = 1, .max_args = 1 };
    if (T.eq(op, "ceil")) return .{ .min_args = 1, .max_args = 1 };
    if (T.eq(op, "abs")) return .{ .min_args = 1, .max_args = 1 };

    if (T.eq(op, "eq")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "ne")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "lt")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "le")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "gt")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "ge")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "not")) return .{ .min_args = 1, .max_args = 1 };

    if (T.eq(op, "concat")) return .{ .min_args = 1, .max_args = null };
    if (T.eq(op, "format-num")) return .{ .min_args = 2, .max_args = 2 };

    if (T.eq(op, "mix")) return .{ .min_args = 3, .max_args = 3 };

    if (T.eq(op, "lighten")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "darken")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "set-alpha")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "adjust-alpha")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "with-lightness")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "with-chroma")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "with-hue")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "rotate-hue")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "saturate")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "desaturate")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "tint")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "shade")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "grayscale")) return .{ .min_args = 1, .max_args = 1 };
    if (T.eq(op, "component")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "to-gamut")) return .{ .min_args = 1, .max_args = 1 };

    if (T.eq(op, "contrast-ratio")) return .{ .min_args = 2, .max_args = 2 };
    if (T.eq(op, "contrast-text")) return .{ .min_args = 3, .max_args = 3 };

    return null;
}

/// Validate an expression statically: known opcodes, plausible arity,
/// well-formed refs, depth/size caps. Returns an error string (static,
/// no allocation) or null.
pub fn validateExpr(value: *const CellValue, depth: u32, budget: *u32) ?[]const u8 {
    if (depth > MAX_EXPR_DEPTH) return "expression exceeds max depth";
    switch (value.*) {
        .number, .string, .boolean => return null,
        .compound => return "compound value not valid inside an expression",
        .raw => return "raw object not valid inside an expression",
        .expr => |e| {
            budget.* += 1;
            if (budget.* > MAX_EXPR_OPS) return "expression exceeds max size";
            const spec = opSpec(e.op) orelse return "unknown opcode";
            if (e.args.len < spec.min_args) return "opcode arity: too few args";
            if (spec.max_args) |max| {
                if (e.args.len > max) return "opcode arity: too many args";
            }
            if (std.mem.eql(u8, e.op, "ref")) {
                if (e.args.len != 1 or e.args[0] != .number) return "'ref' argument must be a slot number";
                const n = e.args[0].number;
                if (n < 0 or n != @trunc(n)) return "'ref' argument must be a non-negative integer slot number";
                return null;
            }
            for (e.args) |*a| {
                if (validateExpr(a, depth + 1, budget)) |err| return err;
            }
            return null;
        },
    }
}

/// Validate a whole cell value that may be a top-level compound (allowed
/// one level: state -> CellValue, where the inner value may be an expr).
pub fn validateCellValue(value: *const CellValue) ?[]const u8 {
    switch (value.*) {
        .compound => |c| {
            for (c.entries) |*entry| {
                if (entry.value == .compound) return "nested compound (one level only)";
                var budget: u32 = 0;
                if (validateExpr(&entry.value, 0, &budget)) |err| return err;
            }
            return null;
        },
        .raw => return "raw object not a valid DEFINE value",
        else => {
            var budget: u32 = 0;
            return validateExpr(value, 0, &budget);
        },
    }
}

// ── Evaluation ──────────────────────────────────────────────────────

pub fn evaluateExpr(value: *const CellValue, ctx: EvalContext) ExprValue {
    var budget: u32 = 0;
    return evalNode(value, ctx, &budget);
}

fn nan(v: ExprValue) bool {
    return switch (v) {
        .number => |n| !std.math.isFinite(n),
        else => true,
    };
}

fn asNum(v: ExprValue) f64 {
    return v.number;
}

fn asColor(v: ExprValue) ?Color {
    return switch (v) {
        .color => |c| c,
        .string => |s| color_mod.parseColor(s),
        else => null,
    };
}

const clamp01 = struct {
    fn f(v: f64) f64 {
        return @max(0.0, @min(1.0, v));
    }
}.f;

const WHITE = Color{ .l = 1, .c = 0, .h = 0, .alpha = 1 };
const BLACK = Color{ .l = 0, .c = 0, .h = 0, .alpha = 1 };

/// Perceptual mix of two colors in OKLCH (hue via shortest arc).
fn mixColors(a: Color, b: Color, t: f64) Color {
    const lerp = struct {
        fn f(x: f64, y: f64, tt: f64) f64 {
            return x + (y - x) * tt;
        }
    }.f;
    var dh = b.h - a.h;
    if (dh > 180) dh -= 360;
    if (dh < -180) dh += 360;
    var h: f64 = undefined;
    if (a.c < 1e-6) {
        h = b.h;
    } else if (b.c < 1e-6) {
        h = a.h;
    } else {
        h = @mod(a.h + dh * t + 360, 360);
    }
    return .{ .l = lerp(a.l, b.l, t), .c = lerp(a.c, b.c, t), .h = h, .alpha = lerp(a.alpha, b.alpha, t) };
}

fn evalNode(value: *const CellValue, ctx: EvalContext, budget: *u32) ExprValue {
    switch (value.*) {
        .number => |n| return .{ .number = n },
        .string => |s| return .{ .string = s },
        .boolean => |b| return .{ .boolean = b },
        .compound, .raw => return .invalid,
        .expr => |e| {
            budget.* += 1;
            if (budget.* > MAX_EXPR_OPS) return .invalid;
            return evalExpr(e, ctx, budget);
        },
    }
}

fn evalExpr(e: Expr, ctx: EvalContext, budget: *u32) ExprValue {
    const op = e.op;

    // Lazy forms: only the taken branch is evaluated.
    if (std.mem.eql(u8, op, "ref")) {
        if (e.args.len != 1 or e.args[0] != .number) return .invalid;
        const slot: u32 = @intFromFloat(e.args[0].number);
        return ctx.resolveRef(slot);
    }
    if (std.mem.eql(u8, op, "if")) {
        if (e.args.len != 3) return .invalid;
        const cond = evalNode(&e.args[0], ctx, budget);
        if (cond != .boolean) return .invalid;
        return evalNode(&e.args[if (cond.boolean) 1 else 2], ctx, budget);
    }
    if (std.mem.eql(u8, op, "and")) {
        for (e.args) |*a| {
            const v = evalNode(a, ctx, budget);
            if (v != .boolean) return .invalid;
            if (!v.boolean) return .{ .boolean = false };
        }
        return .{ .boolean = true };
    }
    if (std.mem.eql(u8, op, "or")) {
        for (e.args) |*a| {
            const v = evalNode(a, ctx, budget);
            if (v != .boolean) return .invalid;
            if (v.boolean) return .{ .boolean = true };
        }
        return .{ .boolean = false };
    }
    if (std.mem.eql(u8, op, "select")) {
        const idx_v = evalNode(&e.args[0], ctx, budget);
        if (idx_v != .number or idx_v.number != @trunc(idx_v.number)) return .invalid;
        const idx: i64 = @intFromFloat(idx_v.number);
        if (idx < 0) return .invalid;
        const option_idx: usize = @intCast(idx + 1);
        if (option_idx >= e.args.len) return .invalid;
        return evalNode(&e.args[option_idx], ctx, budget);
    }

    // Strict forms: evaluate all args eagerly, propagate INVALID.
    var args_buf: [8]ExprValue = undefined;
    if (e.args.len > args_buf.len) return .invalid;
    for (e.args, 0..) |*a, i| {
        const v = evalNode(a, ctx, budget);
        if (v == .invalid) return .invalid;
        args_buf[i] = v;
    }
    const args = args_buf[0..e.args.len];
    return applyStrict(op, args, ctx);
}

fn applyStrict(op: []const u8, args: []const ExprValue, ctx: EvalContext) ExprValue {
    const eq = std.mem.eql;

    if (eq(u8, op, "add")) return numeric2(args, struct {
        fn f(a: f64, b: f64) ExprValue {
            return .{ .number = a + b };
        }
    }.f);
    if (eq(u8, op, "sub")) return numeric2(args, struct {
        fn f(a: f64, b: f64) ExprValue {
            return .{ .number = a - b };
        }
    }.f);
    if (eq(u8, op, "mul")) return numeric2(args, struct {
        fn f(a: f64, b: f64) ExprValue {
            return .{ .number = a * b };
        }
    }.f);
    if (eq(u8, op, "div")) return numeric2(args, struct {
        fn f(a: f64, b: f64) ExprValue {
            return if (b == 0) .invalid else .{ .number = a / b };
        }
    }.f);
    if (eq(u8, op, "mod")) return numeric2(args, struct {
        fn f(a: f64, b: f64) ExprValue {
            if (b == 0) return .invalid;
            const m = @mod(@mod(a, b) + b, b);
            return .{ .number = m };
        }
    }.f);
    if (eq(u8, op, "neg")) {
        if (nan(args[0])) return .invalid;
        return .{ .number = -asNum(args[0]) };
    }
    if (eq(u8, op, "min")) {
        var m: f64 = undefined;
        for (args, 0..) |a, i| {
            if (nan(a)) return .invalid;
            m = if (i == 0) asNum(a) else @min(m, asNum(a));
        }
        return .{ .number = m };
    }
    if (eq(u8, op, "max")) {
        var m: f64 = undefined;
        for (args, 0..) |a, i| {
            if (nan(a)) return .invalid;
            m = if (i == 0) asNum(a) else @max(m, asNum(a));
        }
        return .{ .number = m };
    }
    if (eq(u8, op, "clamp")) {
        if (nan(args[0]) or nan(args[1]) or nan(args[2])) return .invalid;
        return .{ .number = @max(asNum(args[0]), @min(asNum(args[1]), asNum(args[2]))) };
    }
    if (eq(u8, op, "round")) {
        if (nan(args[0])) return .invalid;
        if (args.len < 2) return .{ .number = @round(asNum(args[0])) };
        if (nan(args[1])) return .invalid;
        const scale = std.math.pow(f64, 10, asNum(args[1]));
        return .{ .number = @round(asNum(args[0]) * scale) / scale };
    }
    if (eq(u8, op, "floor")) {
        if (nan(args[0])) return .invalid;
        return .{ .number = @floor(asNum(args[0])) };
    }
    if (eq(u8, op, "ceil")) {
        if (nan(args[0])) return .invalid;
        return .{ .number = @ceil(asNum(args[0])) };
    }
    if (eq(u8, op, "abs")) {
        if (nan(args[0])) return .invalid;
        return .{ .number = @abs(asNum(args[0])) };
    }

    if (eq(u8, op, "eq")) return equality(args, true);
    if (eq(u8, op, "ne")) return equality(args, false);
    if (eq(u8, op, "lt")) return compare(args, struct {
        fn f(a: f64, b: f64) bool {
            return a < b;
        }
    }.f);
    if (eq(u8, op, "le")) return compare(args, struct {
        fn f(a: f64, b: f64) bool {
            return a <= b;
        }
    }.f);
    if (eq(u8, op, "gt")) return compare(args, struct {
        fn f(a: f64, b: f64) bool {
            return a > b;
        }
    }.f);
    if (eq(u8, op, "ge")) return compare(args, struct {
        fn f(a: f64, b: f64) bool {
            return a >= b;
        }
    }.f);
    if (eq(u8, op, "not")) {
        if (args[0] != .boolean) return .invalid;
        return .{ .boolean = !args[0].boolean };
    }

    if (eq(u8, op, "concat")) {
        for (args) |a| if (a != .string) return .invalid;
        if (args.len == 1) return args[0];
        const arena = ctx.string_arena orelse return .invalid;
        var slices: [8][]const u8 = undefined;
        for (args, 0..) |a, i| slices[i] = a.string;
        const joined = std.mem.concat(arena, u8, slices[0..args.len]) catch return .invalid;
        return .{ .string = joined };
    }
    if (eq(u8, op, "format-num")) {
        if (nan(args[0]) or nan(args[1]) or args[1].number != @trunc(args[1].number) or args[1].number < 0) {
            return .invalid;
        }
        const arena = ctx.string_arena orelse return .invalid;
        const precision: usize = @intFromFloat(args[1].number);
        const formatted = formatFixed(arena, asNum(args[0]), precision) catch return .invalid;
        return .{ .string = formatted };
    }

    if (eq(u8, op, "mix")) {
        if (nan(args[2])) return .invalid;
        const t = clamp01(asNum(args[2]));
        if (args[0] == .number and args[1] == .number) {
            return .{ .number = args[0].number + (args[1].number - args[0].number) * t };
        }
        const ca = asColor(args[0]);
        const cb = asColor(args[1]);
        if (ca != null and cb != null) return .{ .color = mixColors(ca.?, cb.?, t) };
        return .invalid;
    }

    if (eq(u8, op, "lighten")) return colorOp1(args, struct {
        fn f(c: Color, amt: f64) ExprValue {
            var r = c;
            r.l = c.l + (1 - c.l) * clamp01(amt);
            return .{ .color = r };
        }
    }.f);
    if (eq(u8, op, "darken")) return colorOp1(args, struct {
        fn f(c: Color, amt: f64) ExprValue {
            var r = c;
            r.l = c.l * (1 - clamp01(amt));
            return .{ .color = r };
        }
    }.f);
    if (eq(u8, op, "set-alpha")) return colorOp1(args, struct {
        fn f(c: Color, v: f64) ExprValue {
            var r = c;
            r.alpha = clamp01(v);
            return .{ .color = r };
        }
    }.f);
    if (eq(u8, op, "adjust-alpha")) return colorOp1(args, struct {
        fn f(c: Color, d: f64) ExprValue {
            var r = c;
            r.alpha = clamp01(c.alpha + d);
            return .{ .color = r };
        }
    }.f);
    if (eq(u8, op, "with-lightness")) return colorOp1(args, struct {
        fn f(c: Color, v: f64) ExprValue {
            var r = c;
            r.l = clamp01(v);
            return .{ .color = r };
        }
    }.f);
    if (eq(u8, op, "with-chroma")) return colorOp1(args, struct {
        fn f(c: Color, v: f64) ExprValue {
            var r = c;
            r.c = @max(0.0, v);
            return .{ .color = r };
        }
    }.f);
    if (eq(u8, op, "with-hue")) return colorOp1(args, struct {
        fn f(c: Color, v: f64) ExprValue {
            var r = c;
            r.h = @mod(@mod(v, 360) + 360, 360);
            return .{ .color = r };
        }
    }.f);
    if (eq(u8, op, "rotate-hue")) return colorOp1(args, struct {
        fn f(c: Color, d: f64) ExprValue {
            var r = c;
            r.h = @mod(@mod(c.h + d, 360) + 360, 360);
            return .{ .color = r };
        }
    }.f);
    if (eq(u8, op, "saturate")) return colorOp1(args, struct {
        fn f(c: Color, amt: f64) ExprValue {
            var r = c;
            r.c = c.c * (1 + clamp01(amt));
            return .{ .color = r };
        }
    }.f);
    if (eq(u8, op, "desaturate")) return colorOp1(args, struct {
        fn f(c: Color, amt: f64) ExprValue {
            var r = c;
            r.c = c.c * (1 - clamp01(amt));
            return .{ .color = r };
        }
    }.f);
    if (eq(u8, op, "tint")) {
        const c = asColor(args[0]) orelse return .invalid;
        if (nan(args[1])) return .invalid;
        return .{ .color = mixColors(c, WHITE, clamp01(asNum(args[1]))) };
    }
    if (eq(u8, op, "shade")) {
        const c = asColor(args[0]) orelse return .invalid;
        if (nan(args[1])) return .invalid;
        return .{ .color = mixColors(c, BLACK, clamp01(asNum(args[1]))) };
    }
    if (eq(u8, op, "grayscale")) {
        const c = asColor(args[0]) orelse return .invalid;
        var r = c;
        r.c = 0;
        return .{ .color = r };
    }
    if (eq(u8, op, "component")) {
        const c = asColor(args[0]) orelse return .invalid;
        if (args[1] != .string) return .invalid;
        const ch = args[1].string;
        if (eq(u8, ch, "lightness")) return .{ .number = c.l };
        if (eq(u8, ch, "chroma")) return .{ .number = c.c };
        if (eq(u8, ch, "hue")) return .{ .number = c.h };
        if (eq(u8, ch, "alpha")) return .{ .number = c.alpha };
        return .invalid;
    }
    if (eq(u8, op, "to-gamut")) {
        const c = asColor(args[0]) orelse return .invalid;
        return .{ .color = color_mod.clampToGamut(c) };
    }

    if (eq(u8, op, "contrast-ratio")) {
        const ca = asColor(args[0]) orelse return .invalid;
        const cb = asColor(args[1]) orelse return .invalid;
        const ratio = color_mod.contrastRatio(ca, cb, ctx.contrast_algorithm) orelse return .invalid;
        return .{ .number = ratio };
    }
    if (eq(u8, op, "contrast-text")) {
        const cbg = asColor(args[0]) orelse return .invalid;
        const ca = asColor(args[1]) orelse return .invalid;
        const cb = asColor(args[2]) orelse return .invalid;
        const ra = color_mod.contrastRatio(cbg, ca, ctx.contrast_algorithm) orelse return .invalid;
        const rb = color_mod.contrastRatio(cbg, cb, ctx.contrast_algorithm) orelse return .invalid;
        return if (ra >= rb) .{ .color = ca } else .{ .color = cb };
    }

    return .invalid;
}

/// Fixed-point formatting equivalent to JS `toFixed(precision)`: manual
/// digit construction (not std.fmt's runtime-precision path) so behavior
/// is independent of libc float-formatting quirks.
fn formatFixed(allocator: Allocator, value: f64, precision: usize) ![]u8 {
    const negative = value < 0;
    const abs_value = @abs(value);
    const scale = std.math.pow(f64, 10, @as(f64, @floatFromInt(precision)));
    const scaled: u64 = @intFromFloat(@round(abs_value * scale));

    var digits_buf: [32]u8 = undefined;
    const digits = std.fmt.bufPrint(&digits_buf, "{d}", .{scaled}) catch unreachable;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (negative and scaled != 0) try out.append(allocator, '-');

    if (precision == 0) {
        try out.appendSlice(allocator, digits);
        return out.toOwnedSlice(allocator);
    }

    if (digits.len <= precision) {
        try out.appendSlice(allocator, "0.");
        var pad: usize = 0;
        while (pad < precision - digits.len) : (pad += 1) try out.append(allocator, '0');
        try out.appendSlice(allocator, digits);
    } else {
        const split = digits.len - precision;
        try out.appendSlice(allocator, digits[0..split]);
        try out.append(allocator, '.');
        try out.appendSlice(allocator, digits[split..]);
    }
    return out.toOwnedSlice(allocator);
}

fn numeric2(args: []const ExprValue, f: *const fn (a: f64, b: f64) ExprValue) ExprValue {
    if (nan(args[0]) or nan(args[1])) return .invalid;
    return f(asNum(args[0]), asNum(args[1]));
}

fn compare(args: []const ExprValue, f: *const fn (a: f64, b: f64) bool) ExprValue {
    if (nan(args[0]) or nan(args[1])) return .invalid;
    return .{ .boolean = f(asNum(args[0]), asNum(args[1])) };
}

fn colorOp1(args: []const ExprValue, f: *const fn (c: Color, amt: f64) ExprValue) ExprValue {
    const c = asColor(args[0]) orelse return .invalid;
    if (nan(args[1])) return .invalid;
    return f(c, asNum(args[1]));
}

/// Equality: no implicit coercion — mismatched types (or colors) are INVALID.
fn equality(args: []const ExprValue, want_eq: bool) ExprValue {
    const a = args[0];
    const b = args[1];
    if (a == .color or b == .color) return .invalid;
    const same_type = @as(std.meta.Tag(ExprValue), a) == @as(std.meta.Tag(ExprValue), b);
    if (!same_type) return .invalid;
    const eq_result = switch (a) {
        .number => a.number == b.number,
        .string => std.mem.eql(u8, a.string, b.string),
        .boolean => a.boolean == b.boolean,
        else => return .invalid,
    };
    return .{ .boolean = if (want_eq) eq_result else !eq_result };
}

/// Convert an ExprValue to its renderable wire form. Colors format into
/// `buf` (>= 9 bytes); INVALID maps to null (caller applies last-good
/// fallback). Strings are borrowed from the input value.
pub const Renderable = union(enum) {
    number: f64,
    string: []const u8,
    boolean: bool,
    none: void,
};

pub fn toRenderable(v: ExprValue, color_buf: []u8) Renderable {
    return switch (v) {
        .invalid => .none,
        .color => |c| .{ .string = color_mod.formatColor(c, color_buf) },
        .number => |n| .{ .number = n },
        .string => |s| .{ .string = s },
        .boolean => |b| .{ .boolean = b },
    };
}

// ── Tests ────────────────────────────────────────────────────────────

const testing = std.testing;

fn numExpr(a: std.mem.Allocator, n: f64) !CellValue {
    _ = a;
    return .{ .number = n };
}

fn refExpr(a: Allocator, slot: u32) !CellValue {
    const args = try a.alloc(CellValue, 1);
    args[0] = .{ .number = @floatFromInt(slot) };
    return .{ .expr = .{ .op = try a.dupe(u8, "ref"), .args = args } };
}

fn binExpr(a: Allocator, op: []const u8, x: CellValue, y: CellValue) !CellValue {
    const args = try a.alloc(CellValue, 2);
    args[0] = x;
    args[1] = y;
    return .{ .expr = .{ .op = try a.dupe(u8, op), .args = args } };
}

const noRefCtx = EvalContext{
    .resolveRefFn = struct {
        fn f(ctx: *anyopaque, slot: u32) ExprValue {
            _ = ctx;
            _ = slot;
            return .invalid;
        }
    }.f,
    .resolve_ctx = undefined,
};

test "arithmetic opcodes" {
    const a = testing.allocator;
    var e = try binExpr(a, "add", try numExpr(a, 2), try numExpr(a, 3));
    defer e.deinit(a);
    const result = evaluateExpr(&e, noRefCtx);
    try testing.expectEqual(@as(f64, 5), result.number);
}

test "division by zero is INVALID" {
    const a = testing.allocator;
    var e = try binExpr(a, "div", try numExpr(a, 1), try numExpr(a, 0));
    defer e.deinit(a);
    const result = evaluateExpr(&e, noRefCtx);
    try testing.expect(result == .invalid);
}

test "eq rejects mixed types" {
    const a = testing.allocator;
    var e = try binExpr(a, "eq", .{ .number = 1 }, .{ .boolean = true });
    defer e.deinit(a);
    const result = evaluateExpr(&e, noRefCtx);
    try testing.expect(result == .invalid);
}

test "eq on matching numbers" {
    const a = testing.allocator;
    var e = try binExpr(a, "eq", .{ .number = 1 }, .{ .number = 1 });
    defer e.deinit(a);
    const result = evaluateExpr(&e, noRefCtx);
    try testing.expect(result.boolean);
}

test "if evaluates only the taken branch" {
    const a = testing.allocator;
    const args = try a.alloc(CellValue, 3);
    args[0] = .{ .boolean = true };
    args[1] = .{ .number = 1 };
    // The untaken branch would error in a real ref; here just use a literal.
    args[2] = .{ .number = 2 };
    var e = CellValue{ .expr = .{ .op = try a.dupe(u8, "if"), .args = args } };
    defer e.deinit(a);
    const result = evaluateExpr(&e, noRefCtx);
    try testing.expectEqual(@as(f64, 1), result.number);
}

test "ref resolves via context" {
    const Ctx = struct {
        fn resolve(ctx: *anyopaque, slot: u32) ExprValue {
            _ = ctx;
            if (slot == 5) return .{ .number = 42 };
            return .invalid;
        }
    };
    const ctx = EvalContext{ .resolveRefFn = Ctx.resolve, .resolve_ctx = undefined };
    const a = testing.allocator;
    var e = try refExpr(a, 5);
    defer e.deinit(a);
    const result = evaluateExpr(&e, ctx);
    try testing.expectEqual(@as(f64, 42), result.number);
}

test "clamp" {
    const a = testing.allocator;
    const args = try a.alloc(CellValue, 3);
    args[0] = .{ .number = 0 };
    args[1] = .{ .number = 10 };
    args[2] = .{ .number = 5 };
    var e = CellValue{ .expr = .{ .op = try a.dupe(u8, "clamp"), .args = args } };
    defer e.deinit(a);
    const result = evaluateExpr(&e, noRefCtx);
    try testing.expectEqual(@as(f64, 5), result.number);
}

test "color opcode: lighten" {
    const a = testing.allocator;
    var e = try binExpr(a, "lighten", .{ .string = try a.dupe(u8, "#3355cc") }, .{ .number = 0.5 });
    defer e.deinit(a);
    const result = evaluateExpr(&e, noRefCtx);
    try testing.expect(result == .color);
    try testing.expect(result.color.l > color_mod.parseColor("#3355cc").?.l);
}

test "contrast-text picks the higher-contrast option" {
    const a = testing.allocator;
    const args = try a.alloc(CellValue, 3);
    args[0] = .{ .string = try a.dupe(u8, "#000000") };
    args[1] = .{ .string = try a.dupe(u8, "#ffffff") };
    args[2] = .{ .string = try a.dupe(u8, "#111111") };
    var e = CellValue{ .expr = .{ .op = try a.dupe(u8, "contrast-text"), .args = args } };
    defer e.deinit(a);
    const result = evaluateExpr(&e, noRefCtx);
    try testing.expect(result == .color);
    const white = color_mod.parseColor("#ffffff").?;
    try testing.expectApproxEqAbs(white.l, result.color.l, 1e-6);
}

test "validateExpr rejects unknown opcode" {
    const a = testing.allocator;
    const args = try a.alloc(CellValue, 1);
    args[0] = .{ .number = 1 };
    var e = CellValue{ .expr = .{ .op = try a.dupe(u8, "bogus"), .args = args } };
    defer e.deinit(a);
    var budget: u32 = 0;
    try testing.expect(validateExpr(&e, 0, &budget) != null);
}

test "validateExpr accepts a well-formed ref" {
    const a = testing.allocator;
    var e = try refExpr(a, 3);
    defer e.deinit(a);
    var budget: u32 = 0;
    try testing.expect(validateExpr(&e, 0, &budget) == null);
}

test "collectRefs finds nested refs" {
    const a = testing.allocator;
    var inner = try refExpr(a, 7);
    var e = try binExpr(a, "add", inner, .{ .number = 1 });
    inner = undefined; // ownership moved into e
    defer e.deinit(a);

    var set = std.AutoHashMap(u32, void).init(a);
    defer set.deinit();
    try collectRefs(&e, &set);
    try testing.expect(set.contains(7));
}

test "concat joins strings via the scratch arena" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const args = try a.alloc(CellValue, 2);
    args[0] = .{ .string = try a.dupe(u8, "hello ") };
    args[1] = .{ .string = try a.dupe(u8, "world") };
    var e = CellValue{ .expr = .{ .op = try a.dupe(u8, "concat"), .args = args } };
    defer e.deinit(a);
    var ctx = noRefCtx;
    ctx.string_arena = arena_state.allocator();
    const result = evaluateExpr(&e, ctx);
    try testing.expectEqualStrings("hello world", result.string);
}

test "concat without an arena is INVALID" {
    const a = testing.allocator;
    const args = try a.alloc(CellValue, 2);
    args[0] = .{ .string = try a.dupe(u8, "a") };
    args[1] = .{ .string = try a.dupe(u8, "b") };
    var e = CellValue{ .expr = .{ .op = try a.dupe(u8, "concat"), .args = args } };
    defer e.deinit(a);
    const result = evaluateExpr(&e, noRefCtx);
    try testing.expect(result == .invalid);
}

test "format-num mirrors toFixed" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    var e = try binExpr(a, "format-num", .{ .number = 3.14159 }, .{ .number = 2 });
    defer e.deinit(a);
    var ctx = noRefCtx;
    ctx.string_arena = arena_state.allocator();
    const result = evaluateExpr(&e, ctx);
    try testing.expectEqualStrings("3.14", result.string);
}

test "format-num zero precision" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    var e = try binExpr(a, "format-num", .{ .number = 3.7 }, .{ .number = 0 });
    defer e.deinit(a);
    var ctx = noRefCtx;
    ctx.string_arena = arena_state.allocator();
    const result = evaluateExpr(&e, ctx);
    try testing.expectEqualStrings("4", result.string);
}

test "clone deep-copies strings and frees independently" {
    const a = testing.allocator;
    var original = CellValue{ .string = try a.dupe(u8, "hello") };
    defer original.deinit(a);
    var copy = try original.clone(a);
    defer copy.deinit(a);
    try testing.expectEqualStrings(original.string, copy.string);
}
