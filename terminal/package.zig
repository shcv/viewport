//! What a module says about itself, and who signed it (specs/modules.md). Both
//! are custom sections of the WebAssembly file, so it stays one file that any
//! engine can load. The signature comes last and covers all bytes before it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Ed25519 = std.crypto.sign.Ed25519;
const Blake3 = std.crypto.hash.Blake3;

const ABOUT = "viewport.app";
const SIGNATURE = "viewport.signature";
const MAGIC = "\x00asm\x01\x00\x00\x00";
/// Also keeps a signature from being taken for one of something else.
const PURPOSE = "viewport app 1\n";
pub const MOST = 64 << 20;

pub const Want = struct {
    /// What the app calls it.
    name: []const u8,
    interface: []const u8,
    /// For the user.
    why: []const u8 = "",
    /// It works without.
    optional: bool = false,
};

pub const About = struct {
    name: []const u8,
    version: []const u8 = "",
    /// Only a claim. The key is what counts.
    publisher: []const u8 = "",
    about: []const u8 = "",
    /// Kinds of files that it shows, such as "image/png". It gets one from a
    /// want with the interface "content".
    opens: []const []const u8 = &.{},
    wants: []const Want = &.{},
};

pub const Package = struct {
    /// The whole file.
    module: []const u8,
    about: About,
    /// Whoever has the secret key to this made it. The signature is right.
    key: ?[32]u8,
    hash: [32]u8,

    pub fn want(p: *const Package, name: []const u8) ?*const Want {
        for (p.about.wants) |*w| if (std.mem.eql(u8, w.name, name)) return w;
        return null;
    }
};

const Section = struct { start: usize, end: usize, name: []const u8, data: []const u8 };

/// Goes through the sections. Only those with a name of their own have one.
const Sections = struct {
    bytes: []const u8,
    at: usize = MAGIC.len,

    fn next(s: *Sections) !?Section {
        if (s.at == s.bytes.len) return null;
        const start = s.at;
        const id = s.bytes[s.at];
        s.at += 1;
        const size = try s.number(s.bytes.len);
        if (size > s.bytes.len - s.at) return error.Damaged;
        const end = s.at + size;
        defer s.at = end;
        if (id != 0) return .{ .start = start, .end = end, .name = "", .data = "" };
        const len = try s.number(end);
        if (len > end - s.at) return error.Damaged;
        const from = s.at + len;
        return .{ .start = start, .end = end, .name = s.bytes[s.at..from], .data = s.bytes[from..end] };
    }

    fn number(s: *Sections, end: usize) !usize {
        var out: u64 = 0;
        var shift: u6 = 0;
        while (s.at < end) {
            const b = s.bytes[s.at];
            s.at += 1;
            out |= @as(u64, b & 0x7f) << shift;
            if (b & 0x80 == 0) return std.math.cast(u32, out) orelse error.Damaged;
            if (shift == 28) return error.Damaged;
            shift += 7;
        }
        return error.Damaged;
    }
};

/// `module` has to last as long as the result. A wrong signature is an error,
/// and not the same as none.
pub fn read(a: Allocator, module: []const u8, name: []const u8) !Package {
    if (module.len > MOST) return error.TooLarge;
    if (!std.mem.startsWith(u8, module, MAGIC)) return error.NotAModule;
    var hash: [32]u8 = undefined;
    Blake3.hash(module, &hash, .{});
    var out: Package = .{ .module = module, .about = .{ .name = name }, .key = null, .hash = hash };
    var described = false;
    var it: Sections = .{ .bytes = module };
    while (try it.next()) |s| {
        if (std.mem.eql(u8, s.name, ABOUT)) {
            if (described) return error.Damaged;
            described = true;
            out.about = try readAbout(a, s.data);
        } else if (std.mem.eql(u8, s.name, SIGNATURE)) {
            // Nothing may follow that it does not cover.
            if (s.end != module.len or s.data.len != 32 + 64) return error.BadSignature;
            const key = Ed25519.PublicKey.fromBytes(s.data[0..32].*) catch return error.BadSignature;
            Ed25519.Signature.fromBytes(s.data[32..96].*).verifyStrict(&digest(module[0..s.start]), key) catch return error.BadSignature;
            out.key = key.toBytes();
        }
    }
    return out;
}

/// Only what it says, without checking the signature.
pub fn aboutOf(a: Allocator, module: []const u8) !?About {
    if (!std.mem.startsWith(u8, module, MAGIC)) return error.NotAModule;
    var it: Sections = .{ .bytes = module };
    while (try it.next()) |s| if (std.mem.eql(u8, s.name, ABOUT)) return try readAbout(a, s.data);
    return null;
}

fn digest(bytes: []const u8) [PURPOSE.len + 32]u8 {
    var out: [PURPOSE.len + 32]u8 = undefined;
    @memcpy(out[0..PURPOSE.len], PURPOSE);
    Blake3.hash(bytes, out[PURPOSE.len..], .{});
    return out;
}

/// Read an `app.json`, and check it.
pub fn readAbout(a: Allocator, text: []const u8) !About {
    if (text.len > 64 << 10) return error.BadAbout;
    var about = std.json.parseFromSliceLeaky(About, a, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.BadAbout;
    about.name = try clean(a, about.name, 60);
    about.version = try clean(a, about.version, 30);
    about.publisher = try clean(a, about.publisher, 60);
    about.about = try clean(a, about.about, 200);
    if (about.name.len == 0 or about.wants.len > 16 or about.opens.len > 64) return error.BadAbout;
    for (about.opens) |kind| if (!@import("kinds.zig").valid(kind)) return error.BadAbout;
    const wants = try a.dupe(Want, about.wants);
    for (wants, 0..) |*w, i| {
        w.why = try clean(a, w.why, 200);
        if (!word(w.name) or !word(w.interface)) return error.BadAbout;
        for (wants[0..i]) |other| if (std.mem.eql(u8, other.name, w.name)) return error.BadAbout;
    }
    about.wants = wants;
    return about;
}

fn word(s: []const u8) bool {
    if (s.len == 0 or s.len > 32) return false;
    for (s) |b| if (!std.ascii.isLower(b) and !std.ascii.isDigit(b) and b != '-') return false;
    return true;
}

/// Text of a stranger, to stand beside the shell's own: one line, not too long,
/// and without characters that are not seen or turn others around.
pub fn clean(a: Allocator, text: []const u8, most: usize) ![]const u8 {
    if (!std.unicode.utf8ValidateSlice(text)) return error.BadAbout;
    var out: std.ArrayList(u8) = .empty;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    var n: usize = 0;
    var gap = false;
    while (it.nextCodepointSlice()) |s| {
        const p = std.unicode.utf8Decode(s) catch unreachable;
        const space = p <= 0x20 or p == 0xA0 or (p >= 0x2000 and p <= 0x200A) or p == 0x2028 or p == 0x2029 or p == 0x202F or p == 0x3000;
        const hidden = (p >= 0x7F and p < 0xA0) or p == 0xAD or p == 0x34F or p == 0x61C or (p >= 0x200B and p <= 0x200F) or (p >= 0x202A and p <= 0x202E) or (p >= 0x2060 and p <= 0x206F) or p == 0xFEFF or (p >= 0xFFF0 and p <= 0xFFFB) or (p >= 0xE0000 and p <= 0xE0FFF);
        if (hidden) continue;
        if (space) {
            gap = out.items.len > 0;
            continue;
        }
        if (n >= most) {
            try out.appendSlice(a, "…");
            break;
        }
        if (gap) try out.append(a, ' ');
        gap = false;
        try out.appendSlice(a, s);
        n += 1;
    }
    return out.items;
}

/// Add what `about` says, instead of what was there, and drop the signature.
pub fn pack(a: Allocator, module: []const u8, about: []const u8) ![]u8 {
    _ = try readAbout(a, about);
    var out = try strip(a, module, &.{ ABOUT, SIGNATURE });
    try append(a, &out, ABOUT, about);
    return out.items;
}

pub fn sign(a: Allocator, module: []const u8, pair: Ed25519.KeyPair) ![]u8 {
    var out = try strip(a, module, &.{SIGNATURE});
    const signature = try pair.sign(&digest(out.items), null);
    try append(a, &out, SIGNATURE, try std.mem.concat(a, u8, &.{ &pair.public_key.toBytes(), &signature.toBytes() }));
    return out.items;
}

fn strip(a: Allocator, module: []const u8, names: []const []const u8) !std.ArrayList(u8) {
    if (!std.mem.startsWith(u8, module, MAGIC)) return error.NotAModule;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, MAGIC);
    var it: Sections = .{ .bytes = module };
    while (try it.next()) |s| {
        const drop = for (names) |n| {
            if (std.mem.eql(u8, s.name, n)) break true;
        } else false;
        if (!drop) try out.appendSlice(a, module[s.start..s.end]);
    }
    return out;
}

fn append(a: Allocator, out: *std.ArrayList(u8), name: []const u8, data: []const u8) !void {
    var head: [5]u8 = undefined;
    const len = leb(&head, name.len);
    var size: [5]u8 = undefined;
    try out.append(a, 0);
    try out.appendSlice(a, leb(&size, len.len + name.len + data.len));
    try out.appendSlice(a, len);
    try out.appendSlice(a, name);
    try out.appendSlice(a, data);
}

fn leb(buffer: *[5]u8, v: usize) []const u8 {
    var left = v;
    var n: usize = 0;
    while (true) {
        buffer[n] = @intCast(left & 0x7f);
        left >>= 7;
        if (left > 0) buffer[n] |= 0x80;
        n += 1;
        if (left == 0) return buffer[0..n];
    }
}

/// Who an app is: its publisher, its name, and where it came from. Without a
/// signature, only the last two.
pub fn identity(p: *const Package, from: []const u8) [32]u8 {
    var h: Blake3 = .init(.{});
    h.update("viewport identity 1\n");
    if (p.key) |*k| h.update(k) else h.update("nobody");
    for ([_][]const u8{ p.about.name, from }) |part| {
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, part.len, .little);
        h.update(&len);
        h.update(part);
    }
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

/// To compare by eye: the first 10 bytes.
pub fn fingerprint(key: [32]u8) [24]u8 {
    const digits = std.fmt.bytesToHex(key[0..10].*, .lower);
    var out: [24]u8 = undefined;
    for (0..5) |i| {
        @memcpy(out[i * 5 ..][0..4], digits[i * 4 ..][0..4]);
        if (i < 4) out[i * 5 + 4] = ' ';
    }
    return out;
}

const t = std.testing;

test "packed, signed, read, and changed" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // One empty type section.
    const bare = MAGIC ++ "\x01\x01\x00";
    const none = try read(a, bare, "bare");
    try t.expectEqualStrings("bare", none.about.name);
    try t.expectEqual(null, none.key);
    const about = "{\"name\":\"No\u{202E}tes\\n \",\"publisher\":\"Someone\",\"wants\":[{\"name\":\"notes\",\"interface\":\"files\",\"why\":\"To keep them\"}],\"later\":1}";
    const whole = try pack(a, try pack(a, bare, about), about);
    const p = try read(a, whole, "");
    try t.expectEqualStrings("Notes", p.about.name);
    try t.expectEqualStrings("files", p.want("notes").?.interface);
    try t.expectEqual(whole.len, (try pack(a, bare, about)).len);

    const pair: Ed25519.KeyPair = try .generateDeterministic(@splat(7));
    const signed = try sign(a, try sign(a, whole, pair), pair);
    const q = try read(a, signed, "");
    try t.expectEqual(pair.public_key.toBytes(), q.key.?);
    // Any other byte, and anything after it, breaks it.
    for (MAGIC.len..signed.len) |i| {
        const bad = try a.dupe(u8, signed);
        bad[i] ^= 1;
        if (read(a, bad, "")) |r| try t.expectEqual(null, r.key) else |_| {}
    }
    try t.expectError(error.BadSignature, read(a, try std.mem.concat(a, u8, &.{ signed, "\x00\x02\x01x" }), ""));
    for (0..signed.len) |n| if (read(a, signed[0..n], "")) |r| try t.expectEqual(null, r.key) else |_| {};

    // The same app from elsewhere is another one, and so is one by another key.
    const id = identity(&q, "a.example");
    try t.expect(!std.mem.eql(u8, &id, &identity(&q, "b.example")));
    try t.expect(!std.mem.eql(u8, &id, &identity(&p, "a.example")));
    try t.expectEqual(id, identity(&q, "a.example"));
}

test "what an app may not say of itself" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "",
        "[]",
        "{}",
        "{\"name\":\"\u{200B}\"}",
        "{\"name\":\"a\",\"wants\":[{\"name\":\"../x\",\"interface\":\"files\"}]}",
        "{\"name\":\"a\",\"wants\":[{\"name\":\"x\",\"interface\":\"files\"},{\"name\":\"x\",\"interface\":\"camera\"}]}",
    }) |bad| try t.expectError(error.BadAbout, readAbout(a, bad));
    const long = try readAbout(a, "{\"name\":\"" ++ "é" ** 100 ++ "\"}");
    try t.expectEqual(60 * 2 + 3, long.name.len);
}
