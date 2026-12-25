//! Makes the points and steps of a `types.Shape`.
const std = @import("std");
const types = @import("../core/types.zig");
const Shape = types.Shape;
const Point = [2]f32;

/// Everything stays in the arena, usually the one of a frame. After a problem
/// the rest does nothing, and `done` returns the error.
pub const Path = struct {
    arena: std.mem.Allocator,
    points: std.ArrayList(f32) = .empty,
    steps: std.ArrayList(Shape.Step) = .empty,
    /// Where the last step ended, and where its outline began.
    at: Point = .{ 0, 0 },
    first: Point = .{ 0, 0 },
    /// `first` still needs to be added.
    fresh: bool = true,
    /// Nothing said yet where to begin.
    unset: bool = true,
    problem: ?anyerror = null,

    /// With a size of its own, the shape is made to fit its element. Without
    /// one, its points count from the top left of the element.
    pub fn done(p: *const Path, size: ?[2]f32) !Shape {
        if (p.problem) |err| return err;
        const s = size orelse .{ 0, 0 };
        return .{ .points = p.points.items, .steps = p.steps.items, .width = s[0], .height = s[1] };
    }

    /// Begin another outline.
    pub fn move(p: *Path, x: f32, y: f32) void {
        p.at = .{ x, y };
        p.first = p.at;
        p.fresh = true;
        p.unset = false;
    }

    pub fn line(p: *Path, x: f32, y: f32) void {
        p.add(.line, &.{.{ x, y }});
    }

    /// A curve that starts towards `(cx, cy)` and arrives from there.
    pub fn quadratic(p: *Path, cx: f32, cy: f32, x: f32, y: f32) void {
        p.add(.quadratic, &.{ .{ cx, cy }, .{ x, y } });
    }

    /// A curve that starts towards the first point and arrives from the second.
    pub fn cubic(p: *Path, ax: f32, ay: f32, bx: f32, by: f32, x: f32, y: f32) void {
        p.add(.cubic, &.{ .{ ax, ay }, .{ bx, by }, .{ x, y } });
    }

    /// Go back to where this outline began.
    pub fn close(p: *Path) void {
        if (p.fresh) return;
        p.push(.close, &.{});
        p.move(p.first[0], p.first[1]);
    }

    pub fn polygon(p: *Path, points: []const Point) void {
        for (points, 0..) |q, i| if (i == 0) p.move(q[0], q[1]) else p.line(q[0], q[1]);
        p.close();
    }

    pub fn rect(p: *Path, x: f32, y: f32, w: f32, h: f32) void {
        p.polygon(&.{ .{ x, y }, .{ x + w, y }, .{ x + w, y + h }, .{ x, y + h } });
    }

    pub fn circle(p: *Path, x: f32, y: f32, r: f32) void {
        p.move(x + r, y);
        p.arc(x, y, r, 0, std.math.tau);
        p.close();
    }

    /// Part of a circle, from one angle to another in radians. Zero is to the
    /// right, and more is clockwise. A line leads there if it is elsewhere.
    pub fn arc(p: *Path, x: f32, y: f32, r: f32, from: f32, to: f32) void {
        const start: Point = .{ x + r * @cos(from), y + r * @sin(from) };
        if (p.unset) p.move(start[0], start[1]);
        if (std.math.hypot(start[0] - p.at[0], start[1] - p.at[1]) > 1e-3 * @abs(r)) p.line(start[0], start[1]);
        p.turn(.{ x, y }, .{ r, r }, 0, from, to - from);
    }

    /// A smooth curve through all of the points.
    pub fn smooth(p: *Path, points: []const Point, closed: bool) void {
        const n = points.len;
        if (n == 0) return;
        p.move(points[0][0], points[0][1]);
        for (0..if (closed) n else n - 1) |i| {
            const a = if (i > 0) points[i - 1] else if (closed) points[n - 1] else points[0];
            const b = points[i];
            const c = points[(i + 1) % n];
            const d = if (closed or i + 2 < n) points[(i + 2) % n] else c;
            p.cubic(b[0] + (c[0] - a[0]) / 6, b[1] + (c[1] - a[1]) / 6, c[0] - (d[0] - b[0]) / 6, c[1] - (d[1] - b[1]) / 6, c[0], c[1]);
        }
        if (closed) p.close();
    }

    fn add(p: *Path, step: Shape.Step, points: []const Point) void {
        if (p.fresh) {
            if (p.points.items.len > 0) p.push(.move, &.{p.first}) else for (p.first) |v| p.points.append(p.arena, v) catch |err| p.fail(err);
            p.fresh = false;
            p.unset = false;
        }
        p.push(step, points);
        p.at = points[points.len - 1];
    }

    fn push(p: *Path, step: Shape.Step, points: []const Point) void {
        if (p.problem != null) return;
        p.steps.append(p.arena, step) catch |err| return p.fail(err);
        for (points) |q| p.points.appendSlice(p.arena, &q) catch |err| return p.fail(err);
    }

    fn fail(p: *Path, err: anyerror) void {
        if (p.problem == null) p.problem = err;
    }

    /// Part of an ellipse whose axes are turned by `tilt`.
    fn turn(p: *Path, center: Point, r: Point, tilt: f32, from: f32, sweep: f32) void {
        if (!std.math.isFinite(sweep) or !std.math.isFinite(from)) return p.fail(error.InvalidPath);
        const n = @max(1, @ceil(@min(@abs(sweep), 100) / (std.math.pi / 2.0) - 1e-4));
        const part = sweep / n;
        const k = 4.0 / 3.0 * @tan(part / 4);
        const co = @cos(tilt);
        const si = @sin(tilt);
        var a = from;
        for (0..@intFromFloat(n)) |_| {
            const b = a + part;
            var out: [3]Point = .{
                .{ @cos(a) - k * @sin(a), @sin(a) + k * @cos(a) },
                .{ @cos(b) + k * @sin(b), @sin(b) - k * @cos(b) },
                .{ @cos(b), @sin(b) },
            };
            for (&out) |*q| {
                const x = q[0] * r[0];
                const y = q[1] * r[1];
                q.* = .{ center[0] + x * co - y * si, center[1] + x * si + y * co };
            }
            p.add(.cubic, &out);
            a = b;
        }
    }

    /// The `d` of a path in SVG, which is how most icons come.
    pub fn svg(p: *Path, d: []const u8) void {
        var in: Reader = .{ .text = d };
        var command: u8 = 0;
        var control: Point = .{ 0, 0 };
        var before: u8 = 0;
        while (in.command()) |found| {
            if (found) |c| command = c else if (command == 0 or command == 'Z' or command == 'z') return p.fail(error.InvalidPath);
            const upper = std.ascii.toUpper(command);
            const from: Point = if (std.ascii.isLower(command)) p.at else .{ 0, 0 };
            var v: [7]f32 = undefined;
            const count: usize = switch (upper) {
                'Z' => 0,
                'H', 'V' => 1,
                'M', 'L', 'T' => 2,
                'S', 'Q' => 4,
                'C' => 6,
                'A' => 7,
                else => return p.fail(error.InvalidPath),
            };
            for (v[0..count], 0..) |*x, i| x.* = (if (upper == 'A' and (i == 3 or i == 4)) in.flag() else in.number()) orelse return p.fail(error.InvalidPath);
            const at = p.at;
            // Without a curve before it, the control point is where we are.
            const mirror: Point = if (switch (upper) {
                'S' => before == 'C' or before == 'S',
                'T' => before == 'Q' or before == 'T',
                else => false,
            }) .{ 2 * at[0] - control[0], 2 * at[1] - control[1] } else at;
            const x = from[0];
            const y = from[1];
            switch (upper) {
                'Z' => p.close(),
                'M' => {
                    p.move(x + v[0], y + v[1]);
                    // More pairs are lines.
                    command = if (command == 'm') 'l' else 'L';
                },
                'L' => p.line(x + v[0], y + v[1]),
                'H' => p.line(x + v[0], at[1]),
                'V' => p.line(at[0], y + v[0]),
                'C' => {
                    control = .{ x + v[2], y + v[3] };
                    p.cubic(x + v[0], y + v[1], control[0], control[1], x + v[4], y + v[5]);
                },
                'S' => {
                    control = .{ x + v[0], y + v[1] };
                    p.cubic(mirror[0], mirror[1], control[0], control[1], x + v[2], y + v[3]);
                },
                'Q' => {
                    control = .{ x + v[0], y + v[1] };
                    p.quadratic(control[0], control[1], x + v[2], y + v[3]);
                },
                'T' => {
                    control = mirror;
                    p.quadratic(mirror[0], mirror[1], x + v[0], y + v[1]);
                },
                'A' => p.ellipse(v[0], v[1], v[2] * std.math.pi / 180.0, v[3] != 0, v[4] != 0, .{ x + v[5], y + v[6] }),
                else => unreachable,
            }
            before = upper;
        }
        if (in.at < in.text.len) p.fail(error.InvalidPath);
    }

    /// From here to a point, as in SVG 1.1, F.6.5.
    fn ellipse(p: *Path, wide: f32, high: f32, tilt: f32, large: bool, clockwise: bool, to: Point) void {
        var rx = @abs(wide);
        var ry = @abs(high);
        const from = p.at;
        if (rx == 0 or ry == 0) return p.line(to[0], to[1]);
        if (from[0] == to[0] and from[1] == to[1]) return;
        const co = @cos(tilt);
        const si = @sin(tilt);
        const dx = (from[0] - to[0]) / 2;
        const dy = (from[1] - to[1]) / 2;
        const x = co * dx + si * dy;
        const y = co * dy - si * dx;
        const need = x * x / (rx * rx) + y * y / (ry * ry);
        if (need > 1) {
            rx *= @sqrt(need);
            ry *= @sqrt(need);
        }
        const low = rx * rx * y * y + ry * ry * x * x;
        const k = @sqrt(@max(0, (rx * rx * ry * ry - low) / low)) * @as(f32, if (large == clockwise) -1 else 1);
        const cx = k * rx * y / ry;
        const cy = -k * ry * x / rx;
        const a = std.math.atan2((y - cy) / ry, (x - cx) / rx);
        var sweep = std.math.atan2((-y - cy) / ry, (-x - cx) / rx) - a;
        if (clockwise and sweep < 0) sweep += std.math.tau;
        if (!clockwise and sweep > 0) sweep -= std.math.tau;
        p.turn(.{ co * cx - si * cy + (from[0] + to[0]) / 2, si * cx + co * cy + (from[1] + to[1]) / 2 }, .{ rx, ry }, tilt, a, sweep);
    }
};

const Reader = struct {
    text: []const u8,
    at: usize = 0,

    fn space(r: *Reader) void {
        while (r.at < r.text.len and (std.ascii.isWhitespace(r.text[r.at]) or r.text[r.at] == ',')) r.at += 1;
    }

    /// The next command, null inside if a number comes instead, or null.
    fn command(r: *Reader) ??u8 {
        r.space();
        if (r.at >= r.text.len) return null;
        const c = r.text[r.at];
        if (!std.ascii.isAlphabetic(c)) return @as(?u8, null);
        r.at += 1;
        return c;
    }

    /// Flags may stand together with what follows, as in `a1 1 0 012 2`.
    fn flag(r: *Reader) ?f32 {
        r.space();
        if (r.at >= r.text.len or (r.text[r.at] != '0' and r.text[r.at] != '1')) return null;
        defer r.at += 1;
        return if (r.text[r.at] == '1') 1 else 0;
    }

    fn number(r: *Reader) ?f32 {
        r.space();
        const start = r.at;
        var dot = false;
        var digits = false;
        while (r.at < r.text.len) : (r.at += 1) switch (r.text[r.at]) {
            '0'...'9' => digits = true,
            '-', '+' => if (r.at != start and std.ascii.toLower(r.text[r.at - 1]) != 'e') break,
            '.' => if (dot) break else {
                dot = true;
            },
            'e', 'E' => if (!digits) break else {
                dot = true;
            },
            else => break,
        };
        const v = std.fmt.parseFloat(f32, r.text[start..r.at]) catch return null;
        return if (std.math.isFinite(v)) v else null;
    }
};

const t = std.testing;

fn ends(p: *const Path, x: f32, y: f32) !void {
    if (p.problem) |err| return err;
    const v = p.points.items;
    try t.expectApproxEqAbs(x, v[v.len - 2], 0.01);
    try t.expectApproxEqAbs(y, v[v.len - 1], 0.01);
}

test "paths from SVG" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var p: Path = .{ .arena = arena.allocator() };
    // More pairs, no spaces, relative steps, and where a closed outline ends.
    p.svg("M10-5 20 .5.5 1zm2,2h3v-4l1e1 0");
    try ends(&p, 25, -7);
    try t.expectEqualSlices(Shape.Step, &.{ .line, .line, .close, .move, .line, .line, .line }, p.steps.items);
    try t.expectEqualSlices(f32, &.{ 10, -5, 20, 0.5, 0.5, 1, 12, -3, 15, -3, 15, -7 }, p.points.items[0..12]);

    // Half a circle, with its flags together, ends where it should and stays round.
    p = .{ .arena = arena.allocator() };
    p.svg("M2 12a10 10 0 0120 0");
    try ends(&p, 22, 12);
    try t.expectApproxEqAbs(@as(f32, 2), p.points.items[7], 0.01);
    p = .{ .arena = arena.allocator() };
    p.svg("M0 0C0 5 5 5 5 0S10-5 10 0Q12 4 14 0T18 0");
    try ends(&p, 18, 0);
    // The mirrored control points.
    try t.expectEqualSlices(f32, &.{ 5, -5 }, p.points.items[8..10]);
    try t.expectEqualSlices(f32, &.{ 16, -4 }, p.points.items[18..20]);
    for ([_][]const u8{ "5 5", "M1", "M1 1 L", "M0 0 X4 4", "M0 0 L1 1 z 4 4", "M0 0 a1 1 0 2 0 1 1", "M0 0 L1 1 ;" }) |bad| {
        p = .{ .arena = arena.allocator() };
        p.svg(bad);
        try t.expectError(error.InvalidPath, p.done(null));
    }
}

test "arcs, circles and smooth curves" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var p: Path = .{ .arena = arena.allocator() };
    // Like a door: a line, then a quarter of a circle.
    p.move(0, 0);
    p.arc(0, 0, 30, 0, std.math.pi / 2.0);
    try ends(&p, 0, 30);
    try t.expectEqualSlices(Shape.Step, &.{ .line, .cubic }, p.steps.items);
    p.circle(5, 5, 2);
    try ends(&p, 7, 5);
    try t.expectEqual(8, p.steps.items.len);
    p = .{ .arena = arena.allocator() };
    p.smooth(&.{ .{ 0, 0 }, .{ 10, 5 }, .{ 20, 0 } }, false);
    try ends(&p, 20, 0);
    // Level at the top, as its neighbors are equally high.
    try t.expectEqual(5, p.points.items[5]);
}
