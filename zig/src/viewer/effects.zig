//! Effects that the app supplied, by the number of their slot: a function in
//! WGSL that colors pixels. The graphics layer checks and compiles them. See
//! gpu/effect_input.wgsl for what they can use, and "Effects" in specs/app-framework.md.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");

/// Matches Effect in gfx/src/scene.rs.
pub const Source = extern struct {
    source: [*]const u8,
    len: usize,
    id: u32,
    revision: u32,
};

/// Matches Paint in gfx/src/effect.rs: one element with an effect, and the
/// instances that it colors.
pub const Paint = extern struct {
    /// In target pixels, like all that follows.
    box: [4]f32,
    /// Pointer, pixels in a unit, seconds.
    light: [4]f32,
    /// Hover, press, corner radius, kinds of the corners.
    state: [4]f32,
    values: [8]f32,
    opacity: [4]f32,
    effect: u32,
    glyphs: u32,
    first: u32,
    count: u32,
};

/// Where the pointer is if there is none.
const FAR = -1e6;
/// How long a hover or press takes to show, unless the element says.
const MOMENT = 150;

pub const Effects = struct {
    allocator: Allocator,
    map: std.AutoArrayHashMapUnmanaged(u32, Source) = .empty,
    revision: u32 = 0,
    /// For the user to turn off. Then all have their plain color.
    allowed: bool = true,
    /// One that shows depends on where the pointer is.
    follows: bool = false,
    /// Elements that are, or just were, hovered or pressed.
    states: std.AutoArrayHashMapUnmanaged(u32, State) = .empty,
    /// What each source reads, in the order of `map`.
    needs: std.ArrayList(Needs) = .empty,

    pub const Needs = struct { time: bool = false, pointer: bool = false };
    const State = struct { hover: f32 = 0, press: f32 = 0, at: f64, seen: bool = true, resting: bool = false };

    pub fn deinit(self: *Effects) void {
        for (self.map.values()) |s| self.allocator.free(s.source[0..s.len]);
        self.map.deinit(self.allocator);
        self.needs.deinit(self.allocator);
        self.states.deinit(self.allocator);
    }

    /// Copies the source. Setting a number again replaces its effect.
    pub fn set(self: *Effects, id: u32, source: []const u8) !void {
        if (id == 0) return error.InvalidId;
        if (self.map.get(id)) |old| if (std.mem.eql(u8, old.source[0..old.len], source)) return;
        try self.map.ensureUnusedCapacity(self.allocator, 1);
        try self.needs.ensureUnusedCapacity(self.allocator, 1);
        const own = try self.allocator.dupe(u8, source);
        self.remove(id);
        self.revision +%= 1;
        self.map.putAssumeCapacity(id, .{ .source = own.ptr, .len = own.len, .id = id, .revision = self.revision });
        self.needs.appendAssumeCapacity(.{ .time = mentions(source, "time"), .pointer = mentions(source, "pointer") });
    }

    pub fn remove(self: *Effects, id: u32) void {
        const i = self.map.getIndex(id) orelse return;
        const old = self.map.values()[i];
        self.allocator.free(old.source[0..old.len]);
        self.map.swapRemoveAt(i);
        _ = self.needs.swapRemove(i);
    }

    /// The inputs that its source mentions, so it may depend on them.
    pub fn uses(self: *const Effects, id: u32) Needs {
        return self.needs.items[self.map.getIndex(id) orelse return .{}];
    }

    fn mentions(source: []const u8, word: []const u8) bool {
        var rest = source;
        while (std.mem.indexOf(u8, rest, word)) |i| {
            const before = i > 0 and isName(rest[i - 1]);
            rest = rest[i + word.len ..];
            if (!before and (rest.len == 0 or !isName(rest[0]))) return true;
        }
        return false;
    }

    fn isName(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_';
    }

    /// How far an element is hovered and pressed now, and whether that still
    /// changes.
    pub fn progress(self: *Effects, id: u32, hover: bool, press: bool, now: ?f64, how: ?types.Transition) !struct { f32, f32, bool } {
        const to = [2]f32{ @floatFromInt(@intFromBool(hover)), @floatFromInt(@intFromBool(press)) };
        const time = now orelse return .{ to[0], to[1], false };
        const known = self.states.getPtr(id);
        if (known == null and !hover and !press) return .{ 0, 0, false };
        const s = known orelse new: {
            const slot = try self.states.getOrPut(self.allocator, id);
            slot.value_ptr.* = .{ .at = time };
            break :new slot.value_ptr;
        };
        const length: f32 = if (how) |t| t.duration else MOMENT;
        const step: f32 = if (length <= 0) 1 else @floatCast(std.math.clamp((time - s.at) / length, 0, 1));
        s.at = time;
        s.seen = true;
        s.hover += std.math.clamp(to[0] - s.hover, -step, step);
        s.press += std.math.clamp(to[1] - s.press, -step, step);
        s.resting = !hover and !press and s.hover == 0 and s.press == 0;
        return .{ smooth(s.hover), smooth(s.press), s.hover != to[0] or s.press != to[1] };
    }

    /// Forget those that were not drawn since the last call.
    pub fn sweep(self: *Effects) void {
        var i = self.states.count();
        while (i > 0) {
            i -= 1;
            const s = &self.states.values()[i];
            if (!s.seen or s.resting) self.states.swapRemoveAt(i) else s.seen = false;
        }
    }

    fn smooth(x: f32) f32 {
        return x * x * (3 - 2 * x);
    }

    pub fn pointer(at: ?[2]f32) [2]f32 {
        return at orelse .{ FAR, FAR };
    }
};

test "what an effect uses, and how a hover shows" {
    const t = std.testing;
    var all: Effects = .{ .allocator = t.allocator };
    defer all.deinit();
    try all.set(256, "fn effect(p: Pixel) -> vec4f { let runtime = 1.0; return vec4f(p.pointer, runtime, 1.0); }");
    try t.expect(all.uses(256).pointer and !all.uses(256).time and !all.uses(1).pointer);
    const first = all.map.get(256).?.revision;
    try all.set(256, "fn effect(p: Pixel) -> vec4f { return vec4f(p.time); }");
    try t.expect(all.uses(256).time and all.map.get(256).?.revision != first);

    _ = try all.progress(5, true, false, 1000, null);
    all.sweep();
    const half = try all.progress(5, true, false, 1075, null);
    try t.expectApproxEqAbs(0.5, half[0], 0.01);
    try t.expect(half[2]);
    const full = try all.progress(5, true, false, 1200, null);
    try t.expect(full[0] == 1 and !full[2]);
    try t.expect((try all.progress(5, false, false, 1260, null))[0] > 0);
    all.sweep();
    try t.expectEqual(1, all.states.count());
    all.sweep();
    try t.expectEqual(0, all.states.count());
}
