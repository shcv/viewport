//! Changes that take time. An app says only what an element should look like
//! now. This remembers how it was drawn last, and moves from there. It also
//! goes on drawing an element that is gone but has an `exit` pose.
//!
//! There is no clock here. The host says what time it is with each frame, and
//! asks for the next one while `busy`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../../core/types.zig");
const scene = @import("scene.zig");
const Pose = types.Pose;

/// IDs from here on are given out again in each frame, so they say nothing
/// about which element it is.
pub const UNSTABLE: u32 = 0x4000_0000;

/// Opacity, x, y and scale, then background and border color. Colors are
/// multiplied by their alpha, so that one can fade in from nothing.
const Values = @Vector(12, f32);
const movement: @Vector(12, bool) = .{ false, true, true, true } ++ @as([8]bool, @splat(false));

pub const Shown = struct {
    pose: Pose,
    background: ?scene.Color,
    border: ?scene.Color,

    fn values(s: Shown) Values {
        const p = finite(s.pose);
        return .{ p.opacity, p.x, p.y, p.scale } ++ premultiplied(s.background) ++ premultiplied(s.border);
    }

    fn from(v: Values) Shown {
        return .{
            .pose = .{ .opacity = v[0], .x = v[1], .y = v[2], .scale = v[3] },
            .background = color(.{ v[4], v[5], v[6], v[7] }),
            .border = color(.{ v[8], v[9], v[10], v[11] }),
        };
    }
};

/// The same with another pose.
fn posed(v: Values, pose: Pose) Values {
    const p = finite(pose);
    return .{ p.opacity, p.x, p.y, p.scale, v[4], v[5], v[6], v[7], v[8], v[9], v[10], v[11] };
}

fn premultiplied(maybe: ?scene.Color) [4]f32 {
    const c = maybe orelse return @splat(0);
    return .{ @as(f32, @floatFromInt(c.r)) * c.a, @as(f32, @floatFromInt(c.g)) * c.a, @as(f32, @floatFromInt(c.b)) * c.a, c.a };
}

fn color(v: [4]f32) ?scene.Color {
    if (v[3] <= 0) return null;
    return .{ .r = channel(v[0] / v[3]), .g = channel(v[1] / v[3]), .b = channel(v[2] / v[3]), .a = v[3] };
}

fn channel(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0, 255)));
}

/// An app's mistake must not spread to everything drawn after it.
pub fn finite(p: Pose) Pose {
    inline for (std.meta.fields(Pose)) |f| if (!std.math.isFinite(@field(p, f.name)) or @abs(@field(p, f.name)) > 1e6) return .{};
    return .{ .opacity = std.math.clamp(p.opacity, 0, 1), .x = p.x, .y = p.y, .scale = @max(0, p.scale) };
}

/// What an element drew, before its own pose.
pub const Picture = struct {
    rects: std.ArrayList(scene.RectPrimitive) = .empty,
    glyphs: std.ArrayList(scene.GlyphPrimitive) = .empty,
    clip: scene.ClipRect = .FULL,
    box: types.ComputedLayout = .{},

    fn deinit(self: *Picture, a: Allocator) void {
        self.rects.deinit(a);
        self.glyphs.deinit(a);
    }
};

const Track = struct {
    from: Values,
    to: Values,
    start: f64,
    /// For the change going on now, and for the next.
    how: types.Transition,
    next: types.Transition = .{},
    seen: u64,
    /// When it was drawn, among all that were drawn in any frame.
    order: u64 = 0,
    /// Set if it has an exit pose.
    exit: ?Pose = null,
    picture: Picture = .{},
    /// The nearest element around it with an exit pose, whose picture has it.
    inside: ?u32 = null,
    gone: bool = false,

    fn at(self: *const Track, now: f64) Values {
        const p = self.progress(now);
        if (p >= 1) return self.to;
        const k: Values = @splat(self.how.easing.at(p));
        return self.from + (self.to - self.from) * k;
    }

    fn progress(self: *const Track, now: f64) f32 {
        return if (@reduce(.And, self.from == self.to)) 1 else self.how.progress(now - self.start);
    }
};

pub const Animator = struct {
    allocator: Allocator,
    tracks: std.AutoArrayHashMapUnmanaged(u32, Track) = .empty,
    /// In milliseconds, from any starting point. Null: changes are immediate.
    now: ?f64 = null,
    /// The user prefers less motion: things fade, but do not move.
    still: bool = false,
    /// Something will look different a moment from now.
    busy: bool = false,
    frame: u64 = 0,
    drawn: u64 = 0,

    pub fn deinit(self: *Animator) void {
        for (self.tracks.values()) |*t| t.picture.deinit(self.allocator);
        self.tracks.deinit(self.allocator);
    }

    pub fn begin(self: *Animator) void {
        self.frame += 1;
        self.busy = false;
    }

    /// How to draw an element now, given how it should look in the end.
    pub fn show(self: *Animator, id: u32, look: *const types.Look, target: Shown, inside: ?u32) !Shown {
        const now = self.now orelse return target;
        if (id == 0 or id >= UNSTABLE) return target;
        const to = target.values();
        const slot = try self.tracks.getOrPut(self.allocator, id);
        const t = slot.value_ptr;
        const how = look.transition orelse types.Transition{};
        if (!slot.found_existing) {
            t.* = .{ .from = to, .to = to, .start = now, .how = how, .seen = self.frame };
            if (look.enter) |enter| {
                t.from = posed(to, enter);
            }
        } else if (t.gone or @reduce(.Or, t.to != to)) {
            t.from = t.at(now);
            t.to = to;
            t.start = now;
            // Without a transition, only coming back takes time.
            t.how = if (look.transition == null and !t.gone) .{ .duration = 0 } else how;
            t.gone = false;
        }
        t.next = how;
        if (self.still) t.from = @select(f32, movement, t.to, t.from);
        t.seen = self.frame;
        self.drawn += 1;
        t.order = self.drawn;
        t.exit = look.exit;
        t.inside = inside;
        if (t.progress(now) < 1) self.busy = true;
        return .from(t.at(now));
    }

    /// Where to keep what an element with an exit pose drew.
    pub fn keep(self: *Animator, id: u32) ?*Picture {
        if (self.now == null) return null;
        const t = self.tracks.getPtr(id) orelse return null;
        return if (t.exit != null) &t.picture else null;
    }

    /// Call after drawing the tree, whose elements are in `index`. Elements
    /// that went away since the last frame start to leave, or are forgotten.
    pub fn sweep(self: *Animator, index: *const std.AutoHashMap(u32, *types.RenderNode)) void {
        const now = self.now orelse return;
        var i = self.tracks.count();
        while (i > 0) {
            i -= 1;
            const id = self.tracks.keys()[i];
            const t = &self.tracks.values()[i];
            if (t.seen == self.frame) continue;
            // Only out of sight.
            if (index.contains(id)) {
                t.from = t.to;
                continue;
            }
            if (!t.gone) {
                const part = if (t.inside) |outer| !index.contains(outer) and self.tracks.contains(outer) else false;
                const exit = if (part) null else t.exit;
                if (exit) |pose| {
                    t.from = t.at(now);
                    t.to = posed(t.from, pose);
                    if (self.still) t.to = @select(f32, movement, t.from, t.to);
                    t.start = now;
                    t.how = t.next;
                    t.gone = true;
                }
            }
            if (t.gone and t.progress(now) < 1) {
                self.busy = true;
                continue;
            }
            t.picture.deinit(self.allocator);
            self.tracks.swapRemoveAt(i);
        }
    }

    pub const Leaving = struct { pose: Pose, picture: *const Picture };

    /// The elements that are gone but still leaving, in the order they were
    /// drawn. Call after `sweep`, with zero in `last` for the first.
    pub fn leaving(self: *const Animator, last: *u64) ?Leaving {
        const now = self.now orelse return null;
        var found: ?*const Track = null;
        for (self.tracks.values()) |*t| {
            if (t.gone and t.order > last.* and (found == null or t.order < found.?.order)) found = t;
        }
        const t = found orelse return null;
        last.* = t.order;
        return .{ .pose = Shown.from(t.at(now)).pose, .picture = &t.picture };
    }
};
