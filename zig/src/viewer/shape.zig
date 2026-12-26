//! Outlines of any form: from points and steps to lines, to pixels, and
//! whether a point is on one. Both painters and the hit test use this, so they
//! agree. Curves become lines that are less than a tenth of a pixel away.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const Shape = types.Shape;
const Point = [2]f32;

/// Where a shape goes: its points times `k`, plus `at`.
pub const Fit = struct {
    k: f32 = 1,
    at: Point = .{ 0, 0 },

    /// A shape with a size of its own is made to fit the box, in the middle.
    pub fn in(shape: Shape, width: f32, height: f32) Fit {
        if (!(shape.width > 0 and shape.height > 0)) return .{};
        const k = @min(width / shape.width, height / shape.height);
        return .{ .k = k, .at = .{ (width - shape.width * k) / 2, (height - shape.height * k) / 2 } };
    }

    pub fn scaled(f: Fit, s: f32) Fit {
        return .{ .k = f.k * s, .at = .{ f.at[0] * s, f.at[1] * s } };
    }

    fn point(f: Fit, p: Point) Point {
        return .{ p[0] * f.k + f.at[0], p[1] * f.k + f.at[1] };
    }
};

/// Left, top, right, bottom of all points, which contains every curve. Null if
/// there is nothing to draw, or a number is not usable.
pub fn bounds(shape: Shape, fit: Fit) ?[4]f32 {
    if (shape.points.len < 2) return null;
    var out: [4]f32 = .{ std.math.inf(f32), std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
    var i: usize = 0;
    while (i + 1 < shape.points.len) : (i += 2) {
        const p = fit.point(shape.points[i..][0..2].*);
        for (p) |v| if (!std.math.isFinite(v) or @abs(v) > 1e6) return null;
        out = .{ @min(out[0], p[0]), @min(out[1], p[1]), @max(out[2], p[0]), @max(out[3], p[1]) };
    }
    return out;
}

/// Give all outlines to `sink` as `start`, `to` and `end`. Stops where the
/// points run out.
fn walk(shape: Shape, fit: Fit, sink: anytype) !void {
    var i: usize = 0;
    const next = struct {
        fn next(s: Shape, f: Fit, at: *usize) ?Point {
            if (at.* + 2 > s.points.len) return null;
            defer at.* += 2;
            return f.point(s.points[at.*..][0..2].*);
        }
    }.next;
    var first = next(shape, fit, &i) orelse return;
    var p = first;
    var open = false;
    for (shape.steps) |step| {
        if (!open and step != .move and step != .close) {
            try sink.start(p);
            open = true;
        }
        switch (step) {
            .move => {
                if (open) try sink.end(false);
                open = false;
                p = next(shape, fit, &i) orelse return;
                first = p;
            },
            .close => {
                if (open) try sink.end(true);
                open = false;
                p = first;
            },
            .line => {
                p = next(shape, fit, &i) orelse break;
                try sink.to(p);
            },
            .quadratic => {
                const b = next(shape, fit, &i) orelse break;
                const c = next(shape, fit, &i) orelse break;
                const n = parts(bend(p, b, c) / 4);
                for (1..n + 1) |j| {
                    const t = @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(n));
                    const u = 1 - t;
                    try sink.to(mix(.{ p, b, c }, .{ u * u, 2 * u * t, t * t }));
                }
                p = c;
            },
            .cubic => {
                const b = next(shape, fit, &i) orelse break;
                const c = next(shape, fit, &i) orelse break;
                const d = next(shape, fit, &i) orelse break;
                const n = parts(0.75 * @max(bend(p, b, c), bend(b, c, d)));
                for (1..n + 1) |j| {
                    const t = @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(n));
                    const u = 1 - t;
                    try sink.to(mix(.{ p, b, c, d }, .{ u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t }));
                }
                p = d;
            },
        }
    }
    if (open) try sink.end(false);
}

fn bend(a: Point, b: Point, c: Point) f32 {
    return std.math.hypot(a[0] - 2 * b[0] + c[0], a[1] - 2 * b[1] + c[1]);
}

/// How many lines a curve needs, if one line is `off` away from it.
fn parts(off: f32) usize {
    return @intFromFloat(std.math.clamp(@ceil(@sqrt(off / 0.1)), 1, 256));
}

fn mix(points: anytype, weights: [points.len]f32) Point {
    var out: Point = .{ 0, 0 };
    inline for (points, 0..) |p, i| for (&out, p) |*o, v| {
        o.* += v * weights[i];
    };
    return out;
}

/// Lines that go down, and which way they went before.
const Edge = struct { x: f32, y: f32, slope: f32, end: f32, turn: i32 };

const Edges = struct {
    a: Allocator,
    list: std.ArrayList(Edge) = .empty,

    fn add(self: *Edges, p: Point, q: Point) !void {
        if (p[1] == q[1]) return;
        const down = p[1] < q[1];
        const a = if (down) p else q;
        const b = if (down) q else p;
        try self.list.append(self.a, .{ .x = a[0], .y = a[1], .slope = (b[0] - a[0]) / (b[1] - a[1]), .end = b[1], .turn = if (down) 1 else -1 });
    }

    /// Always turning the same way, so that several add up.
    fn convex(self: *Edges, points: []const Point) !void {
        var area: f32 = 0;
        for (points, 0..) |p, i| {
            const q = points[(i + 1) % points.len];
            area += p[0] * q[1] - q[0] * p[1];
        }
        for (points, 0..) |p, i| {
            const q = points[(i + 1) % points.len];
            if (area >= 0) try self.add(p, q) else try self.add(q, p);
        }
    }
};

const Filler = struct {
    edges: *Edges,
    first: Point = .{ 0, 0 },
    last: Point = .{ 0, 0 },

    fn start(self: *Filler, p: Point) !void {
        self.first = p;
        self.last = p;
    }
    fn to(self: *Filler, p: Point) !void {
        try self.edges.add(self.last, p);
        self.last = p;
    }
    fn end(self: *Filler, _: bool) !void {
        try self.edges.add(self.last, self.first);
    }
};

/// Every line as a box, with round corners and ends.
const Stroker = struct {
    edges: *Edges,
    half: f32,
    points: std.ArrayList(Point) = .empty,

    fn start(self: *Stroker, p: Point) !void {
        self.points.clearRetainingCapacity();
        try self.points.append(self.edges.a, p);
    }
    fn to(self: *Stroker, p: Point) !void {
        const last = self.points.getLast();
        if (std.math.hypot(p[0] - last[0], p[1] - last[1]) > 1e-3) try self.points.append(self.edges.a, p);
    }
    fn end(self: *Stroker, closed: bool) !void {
        if (closed) try self.to(self.points.items[0]);
        const points = self.points.items;
        if (points.len == 1) return self.dot(points[0]);
        var before: ?Point = if (closed) self.side(points[points.len - 2], points[points.len - 1]) else null;
        if (!closed) {
            try self.dot(points[0]);
            try self.dot(points[points.len - 1]);
        }
        for (points[0 .. points.len - 1], points[1..]) |p, q| {
            const n = self.side(p, q);
            try self.edges.convex(&.{ off(p, n, 1), off(q, n, 1), off(q, n, -1), off(p, n, -1) });
            if (before) |b| {
                const same = (n[0] * b[0] + n[1] * b[1]) / (self.half * self.half);
                // Between the lines of a curve, flat corners do.
                if (same < 0.9) try self.dot(p) else for ([_]f32{ 1, -1 }) |s| try self.edges.convex(&.{ p, off(p, b, s), off(p, n, s) });
            }
            before = n;
        }
    }

    fn side(self: *const Stroker, p: Point, q: Point) Point {
        const len = std.math.hypot(q[0] - p[0], q[1] - p[1]);
        return .{ -(q[1] - p[1]) / len * self.half, (q[0] - p[0]) / len * self.half };
    }

    fn off(p: Point, n: Point, s: f32) Point {
        return .{ p[0] + n[0] * s, p[1] + n[1] * s };
    }

    fn dot(self: *Stroker, p: Point) !void {
        var ring: [48]Point = undefined;
        const n: usize = @intFromFloat(std.math.clamp(@ceil(7 * @sqrt(self.half)), 8, 48));
        for (ring[0..n], 0..) |*r, i| {
            const angle = std.math.tau * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            r.* = .{ p[0] + @cos(angle) * self.half, p[1] + @sin(angle) * self.half };
        }
        try self.edges.convex(ring[0..n]);
    }
};

/// What to draw of a shape. Numbers are in pixels.
pub const Ink = union(enum) {
    /// What is inside: a point that the outlines go around, not counting turns
    /// that cancel out (the nonzero rule).
    fill,
    /// This wide along the outline, half of it inside.
    stroke: f32,
    /// Full inside, and gone this far outside.
    glow: f32,
    /// Outside, from this far away to that far.
    ring: [2]f32,

    /// How far it reaches outside.
    pub fn reach(ink: Ink) f32 {
        return switch (ink) {
            .fill => 0,
            .stroke => |w| w / 2,
            .glow => |blur| blur,
            .ring => |r| r[1],
        };
    }

    pub fn scaled(ink: Ink, s: f32) Ink {
        return switch (ink) {
            .fill => .fill,
            .stroke => |w| .{ .stroke = w * s },
            .glow => |blur| .{ .glow = blur * s },
            .ring => |r| .{ .ring = .{ r[0] * s, r[1] * s } },
        };
    }

    /// Different for all that look different.
    pub fn numbers(ink: Ink) [3]f32 {
        return switch (ink) {
            .fill => .{ 0, 0, 0 },
            .stroke => |w| .{ 1, w, 0 },
            .glow => |blur| .{ 2, blur, 0 },
            .ring => |r| .{ 3, r[0], r[1] },
        };
    }
};

/// How much of each pixel is covered, from 0 to 255, in an area of `width` by
/// `height` pixels whose top left is `origin`.
pub fn cover(a: Allocator, shape: Shape, fit: Fit, ink: Ink, origin: [2]f32, width: usize, height: usize) Allocator.Error![]u8 {
    if (ink == .glow or ink == .ring) return around(a, shape, fit, ink, origin, width, height);
    const stroke: ?f32 = if (ink == .stroke) ink.stroke else null;
    var here = fit;
    here.at = .{ fit.at[0] - origin[0], fit.at[1] - origin[1] };
    var edges: Edges = .{ .a = a };
    if (stroke) |w| {
        var s: Stroker = .{ .edges = &edges, .half = @max(w, 0.01) / 2 };
        try walk(shape, here, &s);
    } else {
        var f: Filler = .{ .edges = &edges };
        try walk(shape, here, &f);
    }
    std.mem.sort(Edge, edges.list.items, {}, struct {
        fn less(_: void, x: Edge, y: Edge) bool {
            return x.y < y.y;
        }
    }.less);

    const LINES = 16;
    const Crossing = struct { x: f32, turn: i32 };
    const out = try a.alloc(u8, width * height);
    @memset(out, 0);
    // What starts and ends in a pixel, and where full ones begin and end.
    const part = try a.alloc(f32, width + 1);
    const full = try a.alloc(f32, width + 2);
    var active: std.ArrayList(Edge) = .empty;
    var crossings: std.ArrayList(Crossing) = .empty;
    const limit: f32 = @floatFromInt(width);
    var next: usize = 0;
    for (0..height) |row| {
        const top: f32 = @floatFromInt(row);
        while (next < edges.list.items.len and edges.list.items[next].y < top + 1) : (next += 1) try active.append(a, edges.list.items[next]);
        var i: usize = 0;
        while (i < active.items.len) if (active.items[i].end <= top) {
            _ = active.swapRemove(i);
        } else {
            i += 1;
        };
        if (active.items.len == 0) continue;
        @memset(part, 0);
        @memset(full, 0);
        for (0..LINES) |line| {
            const y = top + (@as(f32, @floatFromInt(line)) + 0.5) / LINES;
            crossings.clearRetainingCapacity();
            for (active.items) |e| if (e.y <= y and y < e.end) try crossings.append(a, .{ .x = e.x + (y - e.y) * e.slope, .turn = e.turn });
            std.mem.sort(Crossing, crossings.items, {}, struct {
                fn less(_: void, p: Crossing, q: Crossing) bool {
                    return p.x < q.x;
                }
            }.less);
            var turns: i32 = 0;
            var from: f32 = 0;
            for (crossings.items) |c| {
                const was = turns != 0;
                turns += c.turn;
                if (!was and turns != 0) from = c.x;
                if (!was or turns != 0) continue;
                const x0 = std.math.clamp(from, 0, limit);
                const x1 = std.math.clamp(c.x, 0, limit);
                if (x1 <= x0) continue;
                const p0: usize = @intFromFloat(x0);
                const p1: usize = @intFromFloat(x1);
                if (p0 == p1) part[p0] += x1 - x0 else {
                    part[p0] += @as(f32, @floatFromInt(p0 + 1)) - x0;
                    full[p0 + 1] += 1;
                    full[p1] -= 1;
                    part[p1] += x1 - @as(f32, @floatFromInt(p1));
                }
            }
        }
        var run: f32 = 0;
        for (out[row * width ..][0..width], part[0..width], full[0..width]) |*o, p, f| {
            run += f;
            o.* = @intFromFloat(@round(std.math.clamp((run + p) / LINES, 0, 1) * 255));
        }
    }
    return out;
}

/// `cover` for what depends on the distance to the outline.
fn around(a: Allocator, shape: Shape, fit: Fit, ink: Ink, origin: [2]f32, width: usize, height: usize) Allocator.Error![]u8 {
    const Lines = struct {
        a: Allocator,
        list: std.ArrayList([4]f32) = .empty,
        first: Point = .{ 0, 0 },
        last: Point = .{ 0, 0 },

        fn start(self: *@This(), p: Point) !void {
            self.first = p;
            self.last = p;
        }
        fn to(self: *@This(), p: Point) !void {
            try self.list.append(self.a, .{ self.last[0], self.last[1], p[0], p[1] });
            self.last = p;
        }
        fn end(self: *@This(), _: bool) !void {
            try self.to(self.first);
        }
    };
    var here = fit;
    here.at = .{ fit.at[0] - origin[0], fit.at[1] - origin[1] };
    var lines: Lines = .{ .a = a };
    try walk(shape, here, &lines);
    const inside = try cover(a, shape, fit, .fill, origin, width, height);
    // Nothing further away than this matters.
    const far = ink.reach() + 1;
    for (0..height) |row| {
        const y = @as(f32, @floatFromInt(row)) + 0.5;
        for (inside[row * width ..][0..width], 0..) |*o, column| {
            const x = @as(f32, @floatFromInt(column)) + 0.5;
            var near = far * far;
            for (lines.list.items) |l| {
                if (@min(l[1], l[3]) - y > far or y - @max(l[1], l[3]) > far) continue;
                const d = .{ l[2] - l[0], l[3] - l[1] };
                const long = d[0] * d[0] + d[1] * d[1];
                const t = if (long > 0) std.math.clamp(((x - l[0]) * d[0] + (y - l[1]) * d[1]) / long, 0, 1) else 0;
                const p = .{ x - l[0] - d[0] * t, y - l[1] - d[1] * t };
                near = @min(near, p[0] * p[0] + p[1] * p[1]);
            }
            const d = if (o.* >= 128) -@sqrt(near) else @sqrt(near);
            const c = switch (ink) {
                .glow => |blur| soft: {
                    const t = std.math.clamp((blur - d) / (2 * blur), 0, 1);
                    break :soft t * t * (3 - 2 * t);
                },
                .ring => |r| std.math.clamp(0.5 + d - r[0], 0, 1) * std.math.clamp(0.5 - d + r[1], 0, 1),
                else => unreachable,
            };
            o.* = @intFromFloat(@round(c * 255));
        }
    }
    return inside;
}

const Finder = struct {
    p: Point,
    turns: i32 = 0,
    /// The square of the distance to the outline.
    near: f32 = std.math.inf(f32),
    first: Point = .{ 0, 0 },
    last: Point = .{ 0, 0 },

    fn start(self: *Finder, p: Point) !void {
        self.first = p;
        self.last = p;
    }
    fn to(self: *Finder, q: Point) !void {
        const p = self.last;
        const d = .{ q[0] - p[0], q[1] - p[1] };
        const long = d[0] * d[0] + d[1] * d[1];
        const t = if (long > 0) std.math.clamp(((self.p[0] - p[0]) * d[0] + (self.p[1] - p[1]) * d[1]) / long, 0, 1) else 0;
        const x = self.p[0] - p[0] - d[0] * t;
        const y = self.p[1] - p[1] - d[1] * t;
        self.near = @min(self.near, x * x + y * y);
        self.cross(q);
    }
    fn end(self: *Finder, closed: bool) !void {
        if (closed) try self.to(self.first) else self.cross(self.first);
    }
    fn cross(self: *Finder, q: Point) void {
        const p = self.last;
        self.last = q;
        if ((p[1] <= self.p[1]) == (q[1] <= self.p[1])) return;
        const x = p[0] + (self.p[1] - p[1]) / (q[1] - p[1]) * (q[0] - p[0]);
        if (x > self.p[0]) self.turns += if (p[1] < q[1]) 1 else -1;
    }
};

/// Whether a point, from the top left of the box, is on what is drawn. A line
/// can be hit from 4 units away, or nobody could click it.
pub fn hit(shape: Shape, width: f32, height: f32, filled: bool, stroke: ?f32, x: f32, y: f32) bool {
    const fit: Fit = .in(shape, width, height);
    if (bounds(shape, fit) == null) return false;
    var f: Finder = .{ .p = .{ x, y } };
    walk(shape, fit, &f) catch unreachable;
    if (filled and f.turns != 0) return true;
    const reach = @max(4, (stroke orelse return false) / 2);
    return f.near <= reach * reach;
}

const testing = std.testing;

fn total(bytes: []const u8) f64 {
    var sum: f64 = 0;
    for (bytes) |b| sum += @floatFromInt(b);
    return sum / 255;
}

test "a circle of four curves has the area of a circle, and so has its line" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const k = 0.5522847 * 40;
    const circle: Shape = .{
        .points = &.{ 90, 50, 90, 50 + k, 50 + k, 90, 50, 90, 50 - k, 90, 10, 50 + k, 10, 50, 10, 50 - k, 50 - k, 10, 50, 10, 50 + k, 10, 90, 50 - k, 90, 50 },
        .steps = &.{ .cubic, .cubic, .cubic, .cubic, .close },
    };
    const inside = try cover(a, circle, .{}, .fill, .{ 0, 0 }, 100, 100);
    try testing.expectApproxEqRel(@as(f64, std.math.pi * 40 * 40), total(inside), 0.004);
    try testing.expectEqual(255, inside[50 * 100 + 50]);
    try testing.expectEqual(0, inside[0]);
    const line = try cover(a, circle, .{}, .{ .stroke = 4 }, .{ 0, 0 }, 100, 100);
    try testing.expectApproxEqRel(@as(f64, std.math.tau * 40 * 4), total(line), 0.01);
    // In a part of it, the same pixels.
    const part = try cover(a, circle, .{}, .fill, .{ 60, 10 }, 40, 30);
    for (0..30) |y| try testing.expectEqualSlices(u8, inside[(y + 10) * 100 + 60 ..][0..40], part[y * 40 ..][0..40]);
    try testing.expect(hit(circle, 0, 0, true, null, 50, 50) and !hit(circle, 0, 0, true, null, 15, 15));
    try testing.expect(!hit(circle, 0, 0, false, 2, 50, 50) and hit(circle, 0, 0, false, 2, 87, 50));
}

test "holes, open lines, sharp corners and broken input" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A square with a hole that goes the other way.
    const frame: Shape = .{
        .points = &.{ 0, 0, 20, 0, 20, 20, 0, 20, 5, 5, 5, 15, 15, 15, 15, 5 },
        .steps = &.{ .line, .line, .line, .close, .move, .line, .line, .line, .close },
    };
    try testing.expectApproxEqAbs(@as(f64, 300), total(try cover(a, frame, .{}, .fill, .{ 0, 0 }, 20, 20)), 0.01);
    try testing.expect(!hit(frame, 0, 0, true, null, 10, 10) and hit(frame, 0, 0, true, null, 2, 10));
    // Overlapping parts of a line do not cancel out.
    const cross: Shape = .{ .points = &.{ 0, 10, 20, 10, 10, 0, 10, 20 }, .steps = &.{ .line, .move, .line } };
    const pixels = try cover(a, cross, .{}, .{ .stroke = 4 }, .{ 0, 0 }, 20, 20);
    try testing.expectEqual(255, pixels[10 * 20 + 10]);
    // Made to fit, in the middle.
    const small: Shape = .{ .points = &.{ 0, 0, 2, 0, 2, 1, 0, 1 }, .steps = &.{ .line, .line, .line, .close }, .width = 2, .height = 1 };
    const fitted = try cover(a, small, .in(small, 20, 20), .fill, .{ 0, 0 }, 20, 20);
    try testing.expectApproxEqAbs(@as(f64, 200), total(fitted), 0.01);
    try testing.expectEqual(0, fitted[4 * 20 + 10]);
    try testing.expectEqual(255, fitted[5 * 20 + 10]);

    try testing.expect(bounds(.{ .points = &.{ 0, std.math.nan(f32) } }, .{}) == null);
    var random = std.Random.DefaultPrng.init(3);
    const r = random.random();
    for (0..300) |_| {
        var points: [40]f32 = undefined;
        for (&points) |*p| p.* = r.float(f32) * 60 - 20;
        var steps: [16]Shape.Step = undefined;
        for (&steps) |*s| s.* = r.enumValue(Shape.Step);
        const any: Shape = .{ .points = points[0..r.uintLessThan(usize, 41)], .steps = &steps };
        _ = try cover(a, any, .{}, switch (r.uintLessThan(u8, 4)) {
            0 => .fill,
            1 => .{ .stroke = r.float(f32) * 9 },
            2 => .{ .glow = 1 + r.float(f32) * 9 },
            else => .{ .ring = .{ 2, 4 } },
        }, .{ 0, 0 }, 20, 20);
        _ = hit(any, 0, 0, true, 1, 5, 5);
    }
}

test "a glow and a ring follow the outline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A triangle, so that its box is far from the slope in the top right.
    const s: Shape = .{ .points = &.{ 10, 10, 30, 30, 10, 30 }, .steps = &.{ .line, .line, .close } };
    const at = struct {
        fn at(pixels: []const u8, x: usize, y: usize) u8 {
            return pixels[y * 40 + x];
        }
    }.at;
    const glow = try cover(a, s, .{}, .{ .glow = 6 }, .{ 0, 0 }, 40, 40);
    try testing.expectEqual(0, at(glow, 28, 12));
    try testing.expect(at(glow, 22, 18) > 20 and at(glow, 22, 18) < 128 and at(glow, 14, 26) > 200);
    const ring = try cover(a, s, .{}, .{ .ring = .{ 2, 4 } }, .{ 0, 0 }, 40, 40);
    // Beside the left edge, three away. Nothing inside, and nothing further out.
    try testing.expectEqual(255, at(ring, 7, 20));
    try testing.expect(at(ring, 9, 20) == 0 and at(ring, 14, 26) == 0 and at(ring, 4, 20) == 0 and at(ring, 28, 12) == 0);
    try testing.expect(at(ring, 22, 18) > 200);
}
