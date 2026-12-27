//! Data to show without knowing it in advance: a table, or a tree if it has
//! no rows. It reads JSON, CSV, and Isoform snapshots, which bring their own
//! schema. `present.zig` makes a view of it, and `write` plain text.
//!
//! What is read can come from anywhere. Nothing in it is trusted, and text
//! loses its control characters before it is shown.
const std = @import("std");
const Allocator = std.mem.Allocator;
const isoform = struct {
    const Budgets = @import("../vendor/isoform/budgets.zig").Budgets;
    const schema = @import("../vendor/isoform/schema.zig");
    const positioned = @import("../vendor/isoform/positioned.zig");
    const Snapshot = @import("../vendor/isoform/snapshot.zig").Snapshot;
    const encode = @import("../vendor/isoform/snapshot.zig").encode;
    const Reader = @import("../vendor/isoform/reader.zig").TaggedReader;
    const Writer = @import("../vendor/isoform/writer.zig").TaggedWriter;
};

/// What a snapshot for this says it is.
pub const FORMAT = "viewport.data/1";
/// Names of what a schema can carry besides its fields.
pub const HINTS = "viewport.hints/1";
pub const VIEW = "viewport.view/1";
/// The bind type of a field with bytes that are JSON. Isoform leaves codes
/// from 256 on to protocols such as this one.
pub const JSON = 256;

const MOST_FIELDS = 64;
const DEEPEST = 32;

pub const Value = union(enum) {
    none,
    truth: bool,
    whole: i64,
    number: f64,
    text: []const u8,
    /// Milliseconds since 1970.
    time: i64,
    /// Nanoseconds.
    lasting: i64,
    bytes: []const u8,
    list: []const Value,
    record: []const Pair,

    pub const Pair = struct { name: []const u8, value: Value };

    pub fn branch(v: Value) bool {
        return switch (v) {
            .list => |l| l.len > 0,
            .record => |r| r.len > 0,
            else => false,
        };
    }

    fn numeric(v: Value) ?f64 {
        return switch (v) {
            .whole, .time, .lasting => |n| @floatFromInt(n),
            .number => |n| n,
            .truth => |b| @floatFromInt(@intFromBool(b)),
            else => null,
        };
    }
};

pub const Kind = enum { text, whole, number, truth, time, lasting, bytes, nested, mixed };

/// How to write a number. A viewer that does not know one writes it plainly.
pub const Show = enum(u8) {
    auto,
    /// As it is, also if its type suggests something else.
    plain,
    /// A number of bytes.
    size,
    /// Of a hundred.
    percent,
    /// With a bar beside it, as long as it is of the largest.
    bar,
    _,
};

pub const Field = struct {
    name: []const u8,
    kind: Kind = .text,
    /// Its number in the schema it came with.
    id: u32 = 0,
    // What follows are hints.
    title: ?[]const u8 = null,
    show: Show = .auto,
    hidden: bool = false,
    /// The largest number in it, for bars.
    most: f64 = 0,

    pub fn heading(f: *const Field) []const u8 {
        return f.title orelse f.name;
    }

    /// Against the right side.
    pub fn end(f: *const Field) bool {
        return switch (f.kind) {
            .whole, .number, .lasting => true,
            else => false,
        };
    }
};

pub const Sort = struct { field: usize, down: bool = false };

pub const Data = struct {
    arena: std.heap.ArenaAllocator,
    fields: []Field = &.{},
    rows: []const []const Value = &.{},
    /// What it is if it has no rows.
    tree: ?Value = null,
    sort: ?Sort = null,
    /// How it wants to look, if it says so.
    view: ?[]const u8 = null,

    pub fn deinit(d: *Data) void {
        d.arena.deinit();
    }

    pub fn field(d: *const Data, name: []const u8) ?usize {
        return for (d.fields, 0..) |f, i| {
            if (std.mem.eql(u8, f.name, name)) break i;
        } else null;
    }

    /// Call after a change to the fields.
    pub fn measure(d: *Data) void {
        for (d.fields, 0..) |*f, i| {
            f.most = 0;
            for (d.rows) |row| if (row[i].numeric()) |n| {
                if (std.math.isFinite(n)) f.most = @max(f.most, @abs(n));
            };
        }
    }
};

pub const Format = enum { json, csv, tsv, isoform };

/// What this seems to be, if it is any of them.
pub fn guess(name: ?[]const u8, bytes: []const u8) ?Format {
    if (name) |n| {
        const known = .{ .{ ".json", .json }, .{ ".jsonl", .json }, .{ ".ndjson", .json }, .{ ".csv", .csv }, .{ ".tsv", .tsv }, .{ ".snapshot", .isoform } };
        inline for (known) |k| if (std.ascii.endsWithIgnoreCase(n, k[0])) return k[1];
    }
    if (std.mem.indexOf(u8, bytes[0..@min(bytes.len, 32)], "isoform.snapshot/") != null) return .isoform;
    const text = std.mem.trimStart(u8, bytes, " \t\r\n");
    if (text.len > 0 and (text[0] == '{' or text[0] == '[')) return .json;
    const line = bytes[0 .. std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len];
    return if (std.mem.indexOfScalar(u8, line, '\t') != null) .tsv else if (std.mem.indexOfScalar(u8, line, ',') != null) .csv else null;
}

pub fn read(gpa: Allocator, format: Format, bytes: []const u8) !Data {
    var d: Data = .{ .arena = .init(gpa) };
    errdefer d.deinit();
    const a = d.arena.allocator();
    if (format == .isoform) {
        try fromSnapshot(&d, a, bytes);
    } else {
        const text = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
        if (!std.unicode.utf8ValidateSlice(text)) return error.NotText;
        // Values borrow it.
        const own = try a.dupe(u8, text);
        switch (format) {
            .json => try fromJson(&d, a, own),
            .csv => try fromLines(&d, a, own, ','),
            .tsv => try fromLines(&d, a, own, '\t'),
            .isoform => unreachable,
        }
    }
    d.measure();
    return d;
}

// ── JSON ──────────────────────────────────────────────────────────────

fn fromJson(d: *Data, a: Allocator, text: []const u8) !void {
    const v = parseJson(a, text) catch |whole| v: {
        if (whole == error.OutOfMemory) return whole;
        // Or a value on each line.
        var all: std.ArrayList(Value) = .empty;
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| {
            if (std.mem.trim(u8, line, " \t").len == 0) continue;
            try all.append(a, parseJson(a, line) catch return whole);
        }
        if (all.items.len < 2) return whole;
        break :v Value{ .list = all.items };
    };
    try arrange(d, a, v);
}

fn parseJson(a: Allocator, text: []const u8) !Value {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .duplicate_field_behavior = .use_last });
    return convert(a, v, 0);
}

fn convert(a: Allocator, v: std.json.Value, depth: u32) !Value {
    if (depth > DEEPEST) return error.TooDeep;
    return switch (v) {
        .null => .none,
        .bool => |b| .{ .truth = b },
        .integer => |n| .{ .whole = n },
        .float => |n| .{ .number = n },
        .number_string, .string => |s| .{ .text = s },
        .array => |all| .{ .list = l: {
            const out = try a.alloc(Value, all.items.len);
            for (out, all.items) |*to, from| to.* = try convert(a, from, depth + 1);
            break :l out;
        } },
        .object => |all| .{ .record = r: {
            const out = try a.alloc(Value.Pair, all.count());
            for (out, all.keys(), all.values()) |*to, name, from| to.* = .{ .name = name, .value = try convert(a, from, depth + 1) };
            break :r out;
        } },
    };
}

/// Rows if it is a list of records, and a tree otherwise.
fn arrange(d: *Data, a: Allocator, v: Value) !void {
    const all = if (v == .list and v.list.len > 0) v.list else {
        d.tree = v;
        return;
    };
    var known: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (all) |item| {
        if (item != .record) {
            d.tree = v;
            return;
        }
        for (item.record) |pair| try known.put(a, pair.name, {});
        // Not a table, then.
        if (known.count() > MOST_FIELDS) {
            d.tree = v;
            return;
        }
    }
    if (known.count() == 0) {
        d.tree = v;
        return;
    }
    d.fields = try a.alloc(Field, known.count());
    for (d.fields, known.keys(), 1..) |*f, name, id| f.* = .{ .name = name, .id = @intCast(id) };
    const rows = try a.alloc([]const Value, all.len);
    for (rows, all) |*to, item| {
        const row = try a.alloc(Value, d.fields.len);
        @memset(row, .none);
        for (item.record) |pair| row[known.getIndex(pair.name).?] = pair.value;
        to.* = row;
    }
    d.rows = rows;
    for (d.fields, 0..) |*f, i| f.kind = kindOf(rows, i);
}

fn kindOf(rows: []const []const Value, i: usize) Kind {
    var so_far: ?Kind = null;
    for (rows) |row| {
        const kind: Kind = switch (row[i]) {
            .none => continue,
            .list, .record => .nested,
            inline else => |_, tag| @field(Kind, @tagName(tag)),
        };
        const past = so_far orelse kind;
        so_far = if (past == kind) kind else if ((past == .whole or past == .number) and (kind == .whole or kind == .number)) .number else return .mixed;
    }
    return so_far orelse .text;
}

// ── CSV ───────────────────────────────────────────────────────────────

fn fromLines(d: *Data, a: Allocator, text: []const u8, comma: u8) !void {
    var rows: std.ArrayList([]const []const u8) = .empty;
    var row: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '"') {
            var out: std.ArrayList(u8) = .empty;
            i += 1;
            while (true) {
                const end = std.mem.indexOfScalarPos(u8, text, i, '"') orelse return error.OpenQuote;
                try out.appendSlice(a, text[i..end]);
                i = end + 1;
                if (i >= text.len or text[i] != '"') break;
                try out.append(a, '"');
                i += 1;
            }
            const end = std.mem.indexOfAnyPos(u8, text, i, &.{ comma, '\n' }) orelse text.len;
            try out.appendSlice(a, std.mem.trimEnd(u8, text[i..end], "\r"));
            try row.append(a, out.items);
            i = end;
        } else {
            const end = std.mem.indexOfAnyPos(u8, text, i, &.{ comma, '\n' }) orelse text.len;
            try row.append(a, std.mem.trimEnd(u8, text[i..end], "\r"));
            i = end;
        }
        const more = i < text.len and text[i] == comma;
        i += 1;
        if (more) {
            if (i >= text.len) try row.append(a, "");
            if (i < text.len) continue;
        }
        // An empty line is no row.
        if (row.items.len > 1 or row.items[0].len > 0) try rows.append(a, row.items);
        if (row.items.len > MOST_FIELDS) return error.TooManyFields;
        row = .empty;
    }
    if (rows.items.len == 0) return error.Empty;
    var width: usize = 0;
    for (rows.items) |r| width = @max(width, r.len);
    const names = rows.items[0];
    d.fields = try a.alloc(Field, width);
    for (d.fields, 0..) |*f, c| f.* = .{ .id = @intCast(c + 1), .name = if (c < names.len and names[c].len > 0) std.mem.trim(u8, names[c], " ") else try std.fmt.allocPrint(a, "{d}", .{c + 1}) };
    const values = try a.alloc([]Value, rows.items.len - 1);
    for (values) |*v| {
        v.* = try a.alloc(Value, width);
        @memset(v.*, .none);
    }
    for (d.fields, 0..) |*f, c| {
        // Text, unless all of them are something else.
        f.kind = for ([_]Kind{ .truth, .whole, .number }) |kind| {
            var any = false;
            const fits = for (rows.items[1..]) |r| {
                if (c >= r.len or r[c].len == 0) continue;
                any = true;
                if (typed(kind, r[c]) == null) break false;
            } else true;
            if (any and fits) break kind;
        } else .text;
        for (rows.items[1..], values) |r, v| if (c < r.len and r[c].len > 0) {
            v[c] = typed(f.kind, r[c]).?;
        };
    }
    d.rows = @ptrCast(values);
}

fn typed(kind: Kind, text: []const u8) ?Value {
    switch (kind) {
        .truth => return if (std.ascii.eqlIgnoreCase(text, "true")) .{ .truth = true } else if (std.ascii.eqlIgnoreCase(text, "false")) .{ .truth = false } else null,
        .whole, .number => {
            const rest = if (text[0] == '-') text[1..] else text;
            // A phone number or the code of a place is no number.
            if (rest.len == 0 or !std.ascii.isDigit(rest[0]) or (rest[0] == '0' and rest.len > 1 and rest[1] != '.')) return null;
            for (rest) |b| switch (b) {
                '0'...'9' => {},
                '.', 'e', 'E', '-', '+' => if (kind == .whole) return null,
                else => return null,
            };
            return if (kind == .whole) .{ .whole = std.fmt.parseInt(i64, text, 10) catch return null } else .{ .number = std.fmt.parseFloat(f64, text) catch return null };
        },
        else => return .{ .text = text },
    }
}

// ── Isoform ───────────────────────────────────────────────────────────

const budgets: isoform.Budgets = .{ .max_message_size = 64 << 20, .max_depth = DEEPEST };

fn fromSnapshot(d: *Data, a: Allocator, bytes: []const u8) !void {
    // Everything in it is checked before any of it is used.
    const s = try isoform.Snapshot.open(a, try a.dupe(u8, bytes), FORMAT, budgets);
    const top = s.schema.messages[0];
    if (top.fields.len == 0 or top.fields.len > MOST_FIELDS) return error.TooManyFields;
    const codes = try bindTypes(a, s.schema);
    d.fields = try a.alloc(Field, top.fields.len);
    for (d.fields, top.fields, codes[0]) |*f, from, code| f.* = .{ .name = from.name, .id = from.id, .kind = switch (from.kind) {
        .repetition => .nested,
        .blob => if (from.message != null) .nested else switch (code) {
            12 => .text,
            JSON => .nested,
            128 => .text,
            else => .bytes,
        },
        .fixed => switch (code) {
            1 => .truth,
            10, 11 => .number,
            129, 130 => .time,
            131 => .lasting,
            else => .whole,
        },
    } };
    const rows = try a.alloc([]const Value, s.records.len);
    for (rows, s.records) |*to, view| {
        const row = try a.alloc(Value, top.fields.len);
        for (row, 0..) |*v, i| v.* = try fieldValue(a, view, i, codes);
        to.* = row;
    }
    d.rows = rows;
    for (s.schema.metadata) |m| {
        if (std.mem.eql(u8, m.key, VIEW)) d.view = m.value;
        // Without them it still shows.
        if (std.mem.eql(u8, m.key, HINTS)) readHints(d, a, m.value) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    }
}

/// Isoform's own reader checks these but does not keep them.
fn bindTypes(a: Allocator, schema: *const isoform.schema.Schema) ![]const []const u16 {
    var out: std.ArrayList([]const u16) = .empty;
    var top = try isoform.Reader.init(schema.artifact, budgets);
    while (try top.next()) |part| if (part.id == 3) {
        var messages = isoform.schema.Elements.init(part.payload, 4, budgets.max_count);
        while (try messages.next()) |message| {
            var codes: std.ArrayList(u16) = .empty;
            var parts = try isoform.Reader.init(message, budgets);
            while (try parts.next()) |p| if (p.id == 2) {
                var fields = isoform.schema.Elements.init(p.payload, 4, budgets.max_count);
                while (try fields.next()) |f| {
                    var code: u16 = 0;
                    var attributes = try isoform.Reader.init(f, budgets);
                    while (try attributes.next()) |attribute| if (attribute.id == 11) {
                        code = @intCast(isoform.schema.readUInt(attribute.payload));
                    };
                    try codes.append(a, code);
                }
            };
            try out.append(a, codes.items);
        }
    };
    return out.items;
}

fn fieldValue(a: Allocator, view: isoform.positioned.View, i: usize, codes: []const []const u16) anyerror!Value {
    const f = view.layouts.schema.messages[view.type_index].fields[i];
    const code = codes[view.type_index][i];
    if (!view.contains(f.id)) return .none;
    switch (f.kind) {
        .fixed => return fixedValue(view.fixed(f.id).?, code),
        .blob => return if (view.message(f.id)) |inner| recordValue(a, inner, codes) else blobValue(a, view.blob(f.id).?, code),
        .repetition => {
            const all = view.repetition(f.id).?;
            const out = try a.alloc(Value, all.count);
            var it = all.iterator();
            for (out) |*v| {
                const bytes = it.next().?;
                v.* = if (f.element_message) |ref| try recordValue(a, .{ .layouts = view.layouts, .type_index = ref, .bytes = bytes }, codes) else if (f.element_blob) try blobValue(a, bytes, code) else fixedValue(bytes, code);
            }
            return .{ .list = out };
        },
    }
}

fn recordValue(a: Allocator, view: isoform.positioned.View, codes: []const []const u16) anyerror!Value {
    const fields = view.layouts.schema.messages[view.type_index].fields;
    const out = try a.alloc(Value.Pair, fields.len);
    for (out, fields, 0..) |*to, f, i| to.* = .{ .name = f.name, .value = try fieldValue(a, view, i, codes) };
    return .{ .record = out };
}

fn blobValue(a: Allocator, bytes: []const u8, code: u16) !Value {
    if (code == JSON) return parseJson(a, bytes) catch |err| if (err == error.OutOfMemory) err else .{ .bytes = bytes };
    if (code == 12 and std.unicode.utf8ValidateSlice(bytes)) return .{ .text = bytes };
    if (code == 128 and bytes.len == 16) {
        const x = std.fmt.bytesToHex(bytes[0..16], .lower);
        return .{ .text = try std.fmt.allocPrint(a, "{s}-{s}-{s}-{s}-{s}", .{ x[0..8], x[8..12], x[12..16], x[16..20], x[20..32] }) };
    }
    return .{ .bytes = bytes };
}

fn fixedValue(bytes: []const u8, code: u16) Value {
    const raw = isoform.schema.readUInt(bytes);
    const signed: i64 = switch (bytes.len) {
        1 => @as(i8, @bitCast(@as(u8, @truncate(raw)))),
        2 => @as(i16, @bitCast(@as(u16, @truncate(raw)))),
        4 => @as(i32, @bitCast(@as(u32, @truncate(raw)))),
        else => @bitCast(raw),
    };
    return switch (code) {
        1 => .{ .truth = raw != 0 },
        6...9 => .{ .whole = signed },
        10 => if (bytes.len == 4) .{ .number = @as(f32, @bitCast(@as(u32, @truncate(raw)))) } else .{ .whole = signed },
        11 => if (bytes.len == 8) .{ .number = @bitCast(raw) } else .{ .whole = signed },
        129 => .{ .time = signed },
        130 => .{ .time = @divFloor(signed, std.time.ns_per_ms) },
        131 => .{ .lasting = signed },
        else => if (std.math.cast(i64, raw)) |n| .{ .whole = n } else .{ .number = @floatFromInt(raw) },
    };
}

/// Each names a field by its number: 1 `field`, 2 `show`, 3 `title`, 4 `hidden`.
/// They are in a list, field 1. Field 2 is what to sort by, and 3 whether down.
fn readHints(d: *Data, a: Allocator, bytes: []const u8) !void {
    var top = try isoform.Reader.init(bytes, .{});
    while (try top.next()) |part| switch (part.id) {
        1 => {
            var all = isoform.schema.Elements.init(part.payload, 4, MOST_FIELDS);
            while (try all.next()) |one| {
                var r = try isoform.Reader.init(one, .{});
                var f: ?*Field = null;
                while (try r.next()) |p| {
                    if (p.id == 1) {
                        const id = isoform.schema.readUInt(p.payload[0..@min(p.payload.len, 8)]);
                        for (d.fields) |*each| if (each.id == id) {
                            f = each;
                        };
                    }
                    const to = f orelse break;
                    switch (p.id) {
                        2 => if (p.payload.len == 1) {
                            to.show = @enumFromInt(p.payload[0]);
                        },
                        3 => if (std.unicode.utf8ValidateSlice(p.payload)) {
                            to.title = try a.dupe(u8, p.payload);
                        },
                        4 => to.hidden = p.payload.len == 1 and p.payload[0] == 1,
                        else => {},
                    }
                }
            }
        },
        2 => for (d.fields, 0..) |f, i| {
            if (part.payload.len == 4 and f.id == isoform.schema.readUInt(part.payload)) d.sort = .{ .field = i };
        },
        3 => if (d.sort) |*s| {
            s.down = part.payload.len == 1 and part.payload[0] == 1;
        },
        else => {},
    };
}

/// Rows as an Isoform snapshot, with their types, hints and view.
pub fn snapshot(gpa: Allocator, d: *const Data) ![]u8 {
    if (d.fields.len == 0) return error.NoRows;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var fields: std.ArrayList(u8) = .empty;
    var hints: std.ArrayList(u8) = .empty;
    for (d.fields, 1..) |f, id| {
        const width: u8, const code: u16 = switch (f.kind) {
            .truth => .{ 1, 1 },
            .whole => .{ 8, 9 },
            .number => .{ 8, 11 },
            .time => .{ 8, 129 },
            .lasting => .{ 8, 131 },
            .text => .{ 0, 12 },
            .bytes => .{ 0, 0 },
            .nested, .mixed => .{ 0, JSON },
        };
        var w: isoform.Writer = .init(a);
        try w.fieldFixed(1, &number(u32, @intCast(id)));
        try w.fieldFixed(2, &.{if (width > 0) 0 else 1});
        try w.fieldFixed(3, &.{1});
        if (width > 0) try w.fieldFixed(4, &.{width}) else try w.fieldFixed(5, &.{0});
        try w.fieldBlob(10, .varint, if (f.name.len > 0) f.name else "?");
        if (code != 0) try w.fieldFixed(11, &number(u16, code));
        try element(a, &fields, try w.finish());

        if (f.show == .auto and f.title == null and !f.hidden) continue;
        var h: isoform.Writer = .init(a);
        try h.fieldFixed(1, &number(u32, @intCast(id)));
        if (f.show != .auto) try h.fieldFixed(2, &.{@intFromEnum(f.show)});
        if (f.title) |title| try h.fieldBlob(3, .varint, title);
        if (f.hidden) try h.fieldFixed(4, &.{1});
        try element(a, &hints, try h.finish());
    }
    var message: isoform.Writer = .init(a);
    try message.fieldFixed(1, &.{1});
    try message.fieldBlob(2, .varint, fields.items);
    try message.fieldBlob(3, .varint, "Row");
    var messages: std.ArrayList(u8) = .empty;
    try element(a, &messages, try message.finish());

    var metadata: std.ArrayList(u8) = .empty;
    if (hints.items.len > 0 or d.sort != null) {
        var h: isoform.Writer = .init(a);
        if (hints.items.len > 0) try h.fieldBlob(1, .varint, hints.items);
        if (d.sort) |s| {
            try h.fieldFixed(2, &number(u32, @intCast(s.field + 1)));
            if (s.down) try h.fieldFixed(3, &.{1});
        }
        try note(a, &metadata, HINTS, try h.finish());
    }
    if (d.view) |v| try note(a, &metadata, VIEW, v);

    var artifact: isoform.Writer = .init(a);
    try artifact.fieldFixed(1, &number(u16, 1));
    try artifact.fieldFixed(2, &number(u16, 0));
    try artifact.fieldBlob(3, .varint, messages.items);
    if (metadata.items.len > 0) try artifact.fieldBlob(4, .varint, metadata.items);
    const schema = try isoform.schema.Schema.decode(a, try artifact.finish(), .{});

    const records = try a.alloc([]const u8, d.rows.len);
    for (records, d.rows) |*to, row| {
        var w: isoform.Writer = .init(a);
        for (row, d.fields, 1..) |v, f, id| {
            const n: u32 = @intCast(id);
            if (v == .none) continue;
            switch (f.kind) {
                .truth => try w.fieldFixed(n, &.{@intFromBool(v.truth)}),
                .whole => try w.fieldFixed(n, &number(i64, v.whole)),
                .time => try w.fieldFixed(n, &number(i64, v.time)),
                .lasting => try w.fieldFixed(n, &number(i64, v.lasting)),
                .number => try w.fieldFixed(n, &number(u64, @bitCast(v.numeric().?))),
                .text => try w.fieldBlob(n, .varint, v.text),
                .bytes => try w.fieldBlob(n, .varint, v.bytes),
                .nested, .mixed => {
                    var out: std.Io.Writer.Allocating = .init(a);
                    try writeJson(&out.writer, v);
                    try w.fieldBlob(n, .varint, out.written());
                },
            }
        }
        to.* = try w.finish();
    }
    return isoform.encode(gpa, FORMAT, &schema, records, budgets);
}

fn number(comptime T: type, v: T) [@sizeOf(T)]u8 {
    var out: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &out, v, .little);
    return out;
}

fn element(a: Allocator, to: *std.ArrayList(u8), bytes: []const u8) !void {
    try to.appendSlice(a, &number(u32, @intCast(bytes.len)));
    try to.appendSlice(a, bytes);
}

/// In the order of their names.
fn note(a: Allocator, to: *std.ArrayList(u8), key: []const u8, value: []const u8) !void {
    var w: isoform.Writer = .init(a);
    try w.fieldBlob(1, .varint, key);
    try w.fieldBlob(2, .varint, value);
    try element(a, to, try w.finish());
}

// ── As text ───────────────────────────────────────────────────────────

/// A value as people read it, on one line and without control characters.
pub fn words(a: Allocator, v: Value, show: Show) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    writeWords(&out.writer, v, show) catch return error.OutOfMemory;
    return clean(a, out.written());
}

fn writeWords(w: *std.Io.Writer, v: Value, show: Show) std.Io.Writer.Error!void {
    if (v.numeric()) |n| if (v == .whole or v == .number) switch (show) {
        .size => return writeSize(w, n),
        .percent => return w.print("{d:.1} %", .{n}),
        else => {},
    };
    switch (v) {
        .none => {},
        .truth => |b| try w.writeAll(if (b) "yes" else "no"),
        .whole => |n| try w.print("{d}", .{n}),
        .number => |n| if (@abs(n) >= 1e15 or (n != 0 and @abs(n) < 1e-4)) try w.print("{e}", .{n}) else if (show == .bar) try w.print("{d:.1}", .{n}) else try w.print("{d}", .{n}),
        .text => |s| try w.writeAll(s),
        .bytes => |b| try w.print("{d} bytes", .{b.len}),
        .time => |ms| {
            const seconds = std.math.cast(u64, @divFloor(ms, 1000)) orelse return w.print("{d} ms", .{ms});
            // The year 9999 is late enough.
            if (seconds > 253_402_300_799) return w.print("{d} ms", .{ms});
            const at: std.time.epoch.EpochSeconds = .{ .secs = seconds };
            const year = at.getEpochDay().calculateYearDay();
            const month = year.calculateMonthDay();
            const day = at.getDaySeconds();
            try w.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}Z", .{ year.year, month.month.numeric(), month.day_index + 1, day.getHoursIntoDay(), day.getMinutesIntoHour(), day.getSecondsIntoMinute() });
        },
        .lasting => |ns| {
            const n = @abs(ns);
            if (ns < 0) try w.writeByte('-');
            const s = n / std.time.ns_per_s;
            if (n < 1000) try w.print("{d} ns", .{n}) else if (n < 1000_000) try w.print("{d} µs", .{n / 1000}) else if (s < 1) try w.print("{d} ms", .{n / 1000_000}) else if (s < 60) try w.print("{d}.{d} s", .{ s, n / 100_000_000 % 10 }) else if (s < 3600) try w.print("{d} min {d} s", .{ s / 60, s % 60 }) else if (s < 86400) try w.print("{d} h {d} min", .{ s / 3600, s / 60 % 60 }) else try w.print("{d} d {d} h", .{ s / 86400, s / 3600 % 24 });
        },
        .list, .record => try writeJson(w, v),
    }
}

fn writeSize(w: *std.Io.Writer, bytes: f64) !void {
    var n = bytes;
    var unit: usize = 0;
    const units = [_][]const u8{ "B", "kB", "MB", "GB", "TB", "PB" };
    while (@abs(n) >= 999.5 and unit + 1 < units.len) : (unit += 1) n /= 1000;
    if (unit == 0 or @abs(n) >= 99.95) try w.print("{d:.0} {s}", .{ n, units[unit] }) else try w.print("{d:.1} {s}", .{ n, units[unit] });
}

pub fn writeJson(w: *std.Io.Writer, v: Value) std.Io.Writer.Error!void {
    switch (v) {
        .none => try w.writeAll("null"),
        .truth => |b| try w.writeAll(if (b) "true" else "false"),
        .whole, .time, .lasting => |n| try w.print("{d}", .{n}),
        .number => |n| if (std.math.isFinite(n)) try w.print("{d}", .{n}) else try w.writeAll("null"),
        .text => |s| try std.json.Stringify.encodeJsonString(s, .{}, w),
        .bytes => |b| {
            try w.writeByte('"');
            try std.base64.standard.Encoder.encodeWriter(w, b);
            try w.writeByte('"');
        },
        .list => |all| {
            try w.writeByte('[');
            for (all, 0..) |each, i| {
                if (i > 0) try w.writeByte(',');
                try writeJson(w, each);
            }
            try w.writeByte(']');
        },
        .record => |all| {
            try w.writeByte('{');
            for (all, 0..) |pair, i| {
                if (i > 0) try w.writeByte(',');
                try std.json.Stringify.encodeJsonString(pair.name, .{}, w);
                try w.writeByte(':');
                try writeJson(w, pair.value);
            }
            try w.writeByte('}');
        },
    }
}

/// Without anything that a terminal could take for more than text.
pub fn clean(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const bad = struct {
        fn at(text: []const u8, i: usize) usize {
            if (text[i] < 0x20 or text[i] == 0x7f) return 1;
            // The other control characters, from U+0080 to U+009F.
            return if (text[i] == 0xC2 and i + 1 < text.len and text[i + 1] < 0xA0) 2 else 0;
        }
    }.at;
    const first = for (0..s.len) |i| {
        if (bad(s, i) > 0) break i;
    } else return s;
    var out: std.ArrayList(u8) = try .initCapacity(a, s.len);
    out.appendSliceAssumeCapacity(s[0..first]);
    var i = first;
    while (i < s.len) {
        const n = bad(s, i);
        out.appendAssumeCapacity(if (n > 0) ' ' else s[i]);
        i += @max(1, n);
    }
    return out.items;
}

/// How many cells of a terminal a character takes, nearly always.
fn wide(p: u21) u2 {
    return switch (p) {
        0x300...0x36F, 0x200B...0x200F, 0x20D0...0x20FF, 0xFE00...0xFE0F => 0,
        0x1100...0x115F, 0x2E80...0x303E, 0x3041...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F300...0x1F64F, 0x1F680...0x1F6FF, 0x1F900...0x1F9FF, 0x20000...0x3FFFD => 2,
        else => 1,
    };
}

pub fn cells(s: []const u8) usize {
    var n: usize = 0;
    var it: std.unicode.Utf8Iterator = .{ .bytes = s, .i = 0 };
    while (it.nextCodepoint()) |p| n += wide(p);
    return n;
}

fn pad(w: *std.Io.Writer, s: []const u8, width: usize, end: bool, last: bool) !void {
    const n = cells(s);
    if (n <= width) {
        if (end) try w.splatByteAll(' ', width - n);
        try w.writeAll(s);
        if (!end and !last) try w.splatByteAll(' ', width - n);
        return;
    }
    var used: usize = 0;
    var it: std.unicode.Utf8Iterator = .{ .bytes = s, .i = 0 };
    while (it.nextCodepointSlice()) |part| {
        used += wide(std.unicode.utf8Decode(part) catch 0xFFFD);
        if (used + 1 > width) break;
        try w.writeAll(part);
    }
    if (width > 0) try w.writeAll("…");
}

pub const Limits = struct {
    /// In cells.
    width: usize = std.math.maxInt(usize),
    lines: usize = std.math.maxInt(usize),
};

/// As plain text in columns, or a tree with a line for each value.
pub fn write(gpa: Allocator, w: *std.Io.Writer, d: *const Data, limits: Limits) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (d.tree) |v| {
        var left = limits.lines;
        try writeTree(a, w, v, "", 0, limits.width, &left);
        return;
    }
    const rows = d.rows[0..@min(d.rows.len, limits.lines -| 1)];
    var shown: std.ArrayList(usize) = .empty;
    for (d.fields, 0..) |f, i| if (!f.hidden) try shown.append(a, i);
    const widths = try a.alloc(usize, shown.items.len);
    const text = try a.alloc([]const u8, (rows.len + 1) * shown.items.len);
    for (shown.items, widths, 0..) |c, *width, i| {
        const f = &d.fields[c];
        text[i] = try clean(a, f.heading());
        width.* = cells(text[i]);
        for (rows, 1..) |row, y| {
            const s = try words(a, row[c], f.show);
            text[y * shown.items.len + i] = s;
            width.* = @max(width.*, cells(s));
        }
    }
    // The widest give way first, and what still does not fit is left out.
    var many = widths.len;
    while (many > 0) {
        var total: usize = 2 * (many - 1);
        for (widths[0..many]) |v| total +|= v;
        if (total <= limits.width) break;
        const over = total - limits.width;
        var widest: usize = 0;
        var second: usize = 0;
        for (widths[0..many], 0..) |v, i| if (v > widths[widest]) {
            widest = i;
        };
        for (widths[0..many], 0..) |v, i| if (i != widest) {
            second = @max(second, v);
        };
        if (widths[widest] <= 8) many -= 1 else widths[widest] = @max(8, @max(widths[widest] -| over, @min(second, widths[widest] - 1)));
    }
    if (many == 0) return;
    for (0..rows.len + 1) |y| {
        for (0..many) |i| {
            if (i > 0) try w.writeAll("  ");
            try pad(w, text[y * widths.len + i], widths[i], d.fields[shown.items[i]].end(), i + 1 == many);
        }
        try w.writeByte('\n');
    }
}

fn writeTree(a: Allocator, w: *std.Io.Writer, v: Value, name: []const u8, level: usize, width: usize, left: *usize) !void {
    const inside = level + @intFromBool(name.len > 0);
    if (name.len > 0 or !v.branch()) {
        if (left.* == 0) return;
        left.* -= 1;
        const line = try std.fmt.allocPrint(a, "{s}{s}", .{ if (name.len > 0) try std.fmt.allocPrint(a, "{s}: ", .{try clean(a, name)}) else "", if (v.branch()) "" else try words(a, v, .auto) });
        try w.splatByteAll(' ', @min(level * 2, width / 2));
        const free = width - @min(level * 2, width / 2);
        try pad(w, std.mem.trimEnd(u8, line, " "), @min(free, cells(line)), false, true);
        try w.writeByte('\n');
    }
    if (!v.branch()) return;
    switch (v) {
        .record => |all| for (all) |pair| {
            if (left.* == 0) return;
            try writeTree(a, w, pair.value, if (pair.name.len > 0) pair.name else "\"\"", inside, width, left);
        },
        .list => |all| for (all, 0..) |each, i| {
            if (left.* == 0) return;
            try writeTree(a, w, each, try std.fmt.allocPrint(a, "{d}", .{i}), inside, width, left);
        },
        else => unreachable,
    }
}

// ── Sorting and finding ───────────────────────────────────────────────

/// Numbers by size, then text, with what is empty last. Numbers inside text
/// count as such: "item 9" is before "item 10".
pub fn before(x: Value, y: Value) std.math.Order {
    if (x == .none or y == .none) return std.math.order(@intFromBool(x == .none), @intFromBool(y == .none));
    if (x.numeric()) |p| {
        const q = y.numeric() orelse return .lt;
        if (x == .whole and y == .whole) return std.math.order(x.whole, y.whole);
        if (std.math.isNan(p) or std.math.isNan(q)) return std.math.order(@intFromBool(std.math.isNan(p)), @intFromBool(std.math.isNan(q)));
        return std.math.order(p, q);
    }
    if (y.numeric() != null) return .gt;
    return natural(plain(x), plain(y));
}

fn plain(v: Value) []const u8 {
    return switch (v) {
        .text, .bytes => |s| s,
        else => "",
    };
}

fn natural(x: []const u8, y: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < x.len and j < y.len) {
        if (std.ascii.isDigit(x[i]) and std.ascii.isDigit(y[j])) {
            const p = digits(x, &i);
            const q = digits(y, &j);
            if (p.len != q.len) return std.math.order(p.len, q.len);
            const o = std.mem.order(u8, p, q);
            if (o != .eq) return o;
            continue;
        }
        const o = std.math.order(std.ascii.toLower(x[i]), std.ascii.toLower(y[j]));
        if (o != .eq) return o;
        i += 1;
        j += 1;
    }
    const o = std.math.order(x.len - i, y.len - j);
    return if (o == .eq) std.mem.order(u8, x, y) else o;
}

fn digits(s: []const u8, i: *usize) []const u8 {
    while (i.* < s.len and s[i.*] == '0') i.* += 1;
    const from = i.*;
    while (i.* < s.len and std.ascii.isDigit(s[i.*])) i.* += 1;
    return s[from..i.*];
}

/// The rows that have all these words, in this order.
pub fn order(gpa: Allocator, d: *const Data, sort: ?Sort, query: []const u8) ![]u32 {
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (d.rows, 0..) |row, i| {
        _ = arena.reset(.retain_capacity);
        var parts = std.mem.tokenizeScalar(u8, query, ' ');
        while (parts.next()) |part| {
            for (row, d.fields) |v, f| {
                if (f.hidden) continue;
                const s = if (v == .text) v.text else try words(arena.allocator(), v, f.show);
                if (std.ascii.indexOfIgnoreCase(s, part) != null) break;
            } else break;
        } else try out.append(gpa, @intCast(i));
    }
    if (sort) |s| std.mem.sort(u32, out.items, .{ d, s }, struct {
        fn less(by: struct { *const Data, Sort }, x: u32, y: u32) bool {
            const p = by[0].rows[x][by[1].field];
            const q = by[0].rows[y][by[1].field];
            // What is empty stays last in both directions.
            if (p == .none or q == .none) return p != .none and q == .none;
            return before(p, q) == if (by[1].down) std.math.Order.gt else .lt;
        }
    }.less);
    return out.toOwnedSlice(gpa);
}

// ── Tests ─────────────────────────────────────────────────────────────

const t = std.testing;

fn expectText(d: *const Data, limits: Limits, wanted: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try write(t.allocator, &out.writer, d, limits);
    try t.expectEqualStrings(wanted, out.written());
}

test "a list of records is a table" {
    var d = try read(t.allocator, .json,
        \\[{"name":"a\u001b[31m","size":1200,"on":true},{"name":"b","size":3.5,"more":[1,{"x":null}]}]
    );
    defer d.deinit();
    try t.expectEqual(4, d.fields.len);
    try t.expectEqual(Kind.number, d.fields[1].kind);
    try t.expectEqual(Kind.nested, d.fields[3].kind);
    try expectText(&d, .{},
        \\name    size  on   more
        \\a [31m  1200  yes  
        \\b        3.5       [1,{"x":null}]
        \\
    );
    try expectText(&d, .{ .width = 20, .lines = 2 },
        \\name    size  on
        \\a [31m  1200  yes
        \\
    );
}

test "a value on each line, trees, and what is no JSON" {
    var d = try read(t.allocator, .json, "{\"a\":1}\n{\"a\":2}\n");
    defer d.deinit();
    try t.expectEqual(2, d.rows.len);
    var tree = try read(t.allocator, .json, "{\"a\":{\"b\":[true,\"x\"]},\"c\":null}");
    defer tree.deinit();
    try expectText(&tree, .{}, "a:\n  b:\n    0: yes\n    1: x\nc:\n");
    try t.expectError(error.SyntaxError, read(t.allocator, .json, "hello\nyou"));
    try t.expectError(error.NotText, read(t.allocator, .json, "\"\xff\""));
    try t.expectError(error.TooDeep, read(t.allocator, .json, "[" ** 40 ++ "]" ** 40));
}

test "CSV and its types" {
    var d = try read(t.allocator, .csv, "id,phone,\"the \"\"name\"\"\",ok\r\n9,0170,\"a, b\nc\",true\n\n10,0171,d,\n");
    defer d.deinit();
    try t.expectEqual(2, d.rows.len);
    try t.expectEqual(Kind.whole, d.fields[0].kind);
    try t.expectEqual(Kind.text, d.fields[1].kind);
    try t.expectEqualStrings("the \"name\"", d.fields[2].name);
    try t.expectEqualStrings("a, b\nc", d.rows[0][2].text);
    try t.expect(d.rows[1][3] == .none);
    try t.expectError(error.OpenQuote, read(t.allocator, .csv, "a\n\"b"));
    try t.expectEqual(Format.tsv, guess(null, "a\tb\n").?);
    try t.expectEqual(Format.json, guess("x.JSON", "").?);
}

test "sorting and finding" {
    var d = try read(t.allocator, .csv, "name,n\nitem 10,5\nItem 9,\nother,7\n");
    defer d.deinit();
    const by_name = try order(t.allocator, &d, .{ .field = 0 }, "");
    defer t.allocator.free(by_name);
    try t.expectEqualSlices(u32, &.{ 1, 0, 2 }, by_name);
    const by_number = try order(t.allocator, &d, .{ .field = 1, .down = true }, "");
    defer t.allocator.free(by_number);
    try t.expectEqualSlices(u32, &.{ 2, 0, 1 }, by_number);
    const found = try order(t.allocator, &d, null, "ITEM 5");
    defer t.allocator.free(found);
    try t.expectEqualSlices(u32, &.{0}, found);
}

test "snapshots keep types and hints" {
    var d = try read(t.allocator, .json,
        \\[{"file":"a","bytes":48231,"load":12.5,"ok":true,"tags":["x",{"y":1}]},{"file":"b","bytes":9}]
    );
    defer d.deinit();
    d.fields[1].show = .size;
    d.fields[1].title = "Size";
    d.fields[3].hidden = true;
    d.sort = .{ .field = 1, .down = true };
    const bytes = try snapshot(t.allocator, &d);
    defer t.allocator.free(bytes);
    try t.expectEqual(Format.isoform, guess(null, bytes).?);
    var back = try read(t.allocator, .isoform, bytes);
    defer back.deinit();
    try expectText(&back, .{},
        \\file     Size  load  tags
        \\a     48.2 kB  12.5  ["x",{"y":1}]
        \\b         9 B        
        \\
    );
    try t.expectEqual(Sort{ .field = 1, .down = true }, back.sort.?);
    try t.expectEqual(48231, back.fields[1].most);
    // Whatever is damaged is refused as a whole, and nothing breaks.
    const bad = try t.allocator.dupe(u8, bytes);
    defer t.allocator.free(bad);
    for (0..bytes.len) |i| {
        bad[i] ^= 0x15;
        if (read(t.allocator, .isoform, bad)) |v| {
            var ok = v;
            ok.deinit();
        } else |_| {}
        bad[i] = bytes[i];
        try t.expectError(error.Truncated, @as(anyerror!void, if (read(t.allocator, .isoform, bytes[0..i])) |v| {
            var ok = v;
            ok.deinit();
        } else |_| error.Truncated));
    }
}

test "times, spans and sizes" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("2026-12-27 00:31:05Z", try words(a, .{ .time = 1798331465000 }, .auto));
    try t.expectEqualStrings("2 min 5 s", try words(a, .{ .lasting = 125 * std.time.ns_per_s }, .auto));
    try t.expectEqualStrings("1.5 s", try words(a, .{ .lasting = 1500 * std.time.ns_per_ms }, .auto));
    try t.expectEqualStrings("999 B", try words(a, .{ .whole = 999 }, .size));
    try t.expectEqualStrings("1.0 MB", try words(a, .{ .whole = 999_999 }, .size));
    try t.expectEqualStrings("12.3 %", try words(a, .{ .number = 12.34 }, .percent));
}
