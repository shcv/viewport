// constraints.zig — Size rules between elements (specs/app-framework.md §11).
//
// Each axis has two cells per element: its *natural* size (what its content needs)
// and its *final* size (natural, narrowed by its rules). A cell may have
// several sources; they are combined by narrowing a range, as propagators do.
//
//     natural(box)  <- final(children)
//     final(x)      <- natural(x), and the cells its rules name
//
// The cells must form a graph without loops. `Plan.build` checks that from the
// tree alone, before any text is measured and whatever the window size.
// Reading another element's *natural* width is how a group can share the widest
// member's width without a loop.
//
// When sources disagree, the one listed first is kept, and the disagreement is
// reported with both sources and the amount.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const RenderNode = types.RenderNode;
const SizeRule = types.SizeRule;

/// The rules of an element in the viewer, or of one the compiler still has as
/// an app wrote it (see `checked`).
inline fn places(n: anytype) switch (@TypeOf(n)) {
    types.VNode => struct { look: *const types.NodeProps, extra: *const types.NodeProps },
    else => struct { look: *const types.Look, extra: *const types.Extra },
} {
    return if (@TypeOf(n) == types.VNode) .{ .look = &n.props, .extra = &n.props } else .{ .look = n.look, .extra = n.extra };
}

pub fn allRules(n: anytype) []const SizeRule {
    return places(n).extra.rules orelse &.{};
}

pub const Axis = enum(u1) {
    width,
    height,

    /// Whether this rule is about this axis. An element's rules are one list,
    /// and a rule is known by its place in it.
    pub fn has(axis: Axis, rule: SizeRule) bool {
        return @intFromEnum(axis) == @intFromEnum(rule.axis);
    }

    pub fn any(axis: Axis, n: anytype) bool {
        for (allRules(n)) |rule| if (axis.has(rule)) return true;
        return false;
    }

    pub fn fixed(axis: Axis, n: anytype) ?f32 {
        return switch ((if (axis == .width) places(n).look.width else places(n).look.height) orelse return null) {
            .number => |v| v,
            .string => null,
        };
    }

    pub fn min(axis: Axis, n: anytype) ?f32 {
        return if (axis == .width) places(n).look.min_width else places(n).look.min_height;
    }

    pub fn max(axis: Axis, n: anytype) ?f32 {
        return if (axis == .width) places(n).look.max_width else places(n).look.max_height;
    }

    pub fn valid(axis: Axis, rule: SizeRule) bool {
        return std.math.isFinite(rule.scale) and std.math.isFinite(rule.add) and switch (rule.source) {
            .units => |units| std.math.isFinite(units),
            .natural_of => true,
            .width_of => axis == .width,
            .height_of => axis == .height,
        };
    }

    pub fn shortage(axis: Axis, node: u32, missing: f32) Issue {
        return .{ .axis = axis, .node = node, .kind = if (axis == .width) .too_narrow else .too_short, .amount = missing };
    }
};

pub const Range = struct { min: f32 = 0, max: f32 = std.math.inf(f32) };

pub const Issue = struct {
    kind: Kind,
    axis: Axis = .width,
    /// The element with the problem.
    node: u32,
    /// The rule (index on that axis) that was dropped, if one was.
    rule: ?usize = null,
    /// How far apart the sources are, or how much room is missing.
    amount: f32 = 0,
    /// The elements around a loop, in dependency order. Empty otherwise.
    path: []const u32 = &.{},

    pub const Kind = enum {
        /// Sizes depend on each other in a circle. Found without a layout.
        loop,
        /// A rule names an element that does not exist. Found without a layout.
        missing_element,
        /// Rules on one element cannot all hold.
        contradiction,
        /// There is less room than the rules require at this window size.
        too_narrow,
        too_short,
        /// Wrong axis or non-finite source.
        invalid_rule,
    };

    pub fn format(self: Issue, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.kind) {
            .loop => {
                try w.print("Element {d}: its {s} depends on itself (", .{ self.node, @tagName(self.axis) });
                for (self.path) |id| try w.print("{d} -> ", .{id});
                try w.print("{d}). Rule {d} was dropped.", .{ self.path[0], self.rule.? });
            },
            .missing_element => try w.print("Element {d}: rule {d} names an element that does not exist.", .{ self.node, self.rule.? }),
            .contradiction => try w.print("Element {d}: rule {d} disagrees with an earlier one by {d:.0}. The earlier one was kept.", .{ self.node, self.rule.?, self.amount }),
            .too_narrow, .too_short => try w.print("Element {d}: needs {d:.0} more {s} than it has.", .{ self.node, self.amount, @tagName(self.axis) }),
            .invalid_rule => try w.print("Element {d}: invalid {s} rule {d} was dropped.", .{ self.node, @tagName(self.axis), self.rule.? }),
        }
    }
};

const Cell = enum(u1) { natural, final };

/// The order to compute sizes in. It depends only on the tree and its rules,
/// so it can be built and checked in a test or when the app starts.
pub const Plan = struct {
    axis: Axis,
    nodes: []const *const RenderNode,
    index: std.AutoHashMapUnmanaged(u32, usize),
    /// Cells, each after everything it reads.
    order: []const usize,
    /// Rules not to follow, as `node index << 32 | rule`.
    dropped: std.AutoHashMapUnmanaged(u64, void),
    /// Loops and missing elements.
    issues: []const Issue,

    /// Null when no element has rules. `arena` owns everything in the plan.
    pub fn build(arena: Allocator, root: *const RenderNode) Allocator.Error!?Plan {
        return buildAxis(arena, root, .width, null);
    }

    /// `others` has the elements that are laid out already, in other layers.
    pub fn buildAxis(arena: Allocator, root: *const RenderNode, axis: Axis, others: ?*const Others) Allocator.Error!?Plan {
        if (!hasRules(root, axis)) return null;
        var nodes: std.ArrayList(*const RenderNode) = .empty;
        try collect(arena, root, &nodes);
        var index: std.AutoHashMapUnmanaged(u32, usize) = .empty;
        for (nodes.items, 0..) |n, i| try index.put(arena, n.id, i);
        var walk: Walk = .{ .axis = axis, .arena = arena, .nodes = nodes.items, .index = &index, .others = others, .state = try arena.alloc(State, nodes.items.len * 2) };
        @memset(walk.state, .new);
        for (0..walk.state.len) |cell| _ = try walk.visit(cell);
        return .{
            .axis = axis,
            .nodes = nodes.items,
            .index = index,
            .order = walk.order.items,
            .dropped = walk.dropped,
            .issues = walk.issues.items,
        };
    }

    pub fn isDropped(self: *const Plan, node: usize, rule: usize) bool {
        return self.dropped.contains(dropKey(node, rule));
    }
};

fn dropKey(node: usize, rule: usize) u64 {
    return @as(u64, node) << 32 | rule;
}

fn hasRules(node: *const RenderNode, axis: Axis) bool {
    if (axis.any(node)) return true;
    for (node.children.items) |child| if (hasRules(child, axis)) return true;
    return false;
}

fn collect(arena: Allocator, node: *const RenderNode, out: *std.ArrayList(*const RenderNode)) Allocator.Error!void {
    try out.append(arena, node);
    for (node.children.items) |child| try collect(arena, child, out);
}

pub fn fixedWidth(node: *const RenderNode) ?f32 {
    return Axis.width.fixed(node);
}

pub fn sourceCell(index: *const std.AutoHashMapUnmanaged(u32, usize), source: SizeRule.Source) ?usize {
    return switch (source) {
        .units => null,
        .natural_of => |id| (index.get(id) orelse return null) * 2,
        .width_of, .height_of => |id| (index.get(id) orelse return null) * 2 + 1,
    };
}

pub const Others = std.AutoHashMap(u32, *RenderNode);

/// The size of a source that needs no solving.
pub fn known(others: ?*const Others, source: SizeRule.Source) ?f32 {
    const id = switch (source) {
        .units => |v| return v,
        .natural_of => return null,
        .width_of, .height_of => |id| id,
    };
    const box = ((others orelse return null).get(id) orelse return null).computed_layout orelse return null;
    return if (source == .width_of) box.width else box.height;
}

const State = enum { new, open, done };

/// Depth-first search. Reaching an open cell again closes a loop.
const Walk = struct {
    axis: Axis,
    arena: Allocator,
    nodes: []const *const RenderNode,
    index: *const std.AutoHashMapUnmanaged(u32, usize),
    others: ?*const Others,
    state: []State,
    stack: std.ArrayList(Step) = .empty,
    order: std.ArrayList(usize) = .empty,
    dropped: std.AutoHashMapUnmanaged(u64, void) = .empty,
    issues: std.ArrayList(Issue) = .empty,

    const Step = struct { cell: usize, rule: ?usize = null };

    /// Returns the depth to unwind to when a rule was dropped, so that its
    /// element starts again without it.
    fn visit(self: *Walk, cell: usize) Allocator.Error!?usize {
        switch (self.state[cell]) {
            .done => return null,
            .open => return try self.close(cell),
            .new => {},
        }
        self.state[cell] = .open;
        const depth = self.stack.items.len;
        try self.stack.append(self.arena, .{ .cell = cell });
        const n = cell / 2;
        const node = self.nodes[n];
        if (@as(Cell, @enumFromInt(cell % 2)) == .natural) {
            if (self.axis.fixed(node) == null) {
                for (node.children.items) |child| {
                    if (try self.visit(self.index.get(child.id).? * 2 + 1)) |to| {
                        if (to < depth) return self.abandon(depth, to);
                        unreachable; // a natural cell has no rules to drop
                    }
                }
            }
        } else {
            if (try self.visit(cell - 1)) |to| {
                if (to < depth) return self.abandon(depth, to);
                unreachable; // the step to its own content is not a rule
            }
            for (allRules(node), 0..) |rule, r| {
                if (!self.axis.has(rule)) continue;
                if (self.dropped.contains(dropKey(n, r))) continue;
                if (!self.axis.valid(rule)) {
                    try self.dropped.put(self.arena, dropKey(n, r), {});
                    try self.issues.append(self.arena, .{ .axis = self.axis, .kind = .invalid_rule, .node = node.id, .rule = r });
                    continue;
                }
                if (rule.source == .units) continue;
                const source = sourceCell(self.index, rule.source) orelse {
                    if (known(self.others, rule.source) != null) continue;
                    try self.dropped.put(self.arena, dropKey(n, r), {});
                    try self.issues.append(self.arena, .{ .axis = self.axis, .kind = .missing_element, .node = node.id, .rule = r });
                    continue;
                };
                self.stack.items[depth].rule = r;
                if (try self.visit(source)) |to| {
                    if (to < depth) return self.abandon(depth, to);
                    // This rule was the one dropped: go on without it.
                }
                self.stack.items[depth].rule = null;
            }
        }
        _ = self.stack.pop();
        self.state[cell] = .done;
        try self.order.append(self.arena, cell);
        return null;
    }

    fn abandon(self: *Walk, depth: usize, to: usize) usize {
        self.state[self.stack.items[depth].cell] = .new;
        self.stack.shrinkRetainingCapacity(depth);
        return to;
    }

    /// Every loop crosses a rule, since content alone only points down the
    /// tree. The last rule on the loop is dropped.
    fn close(self: *Walk, cell: usize) Allocator.Error!usize {
        const steps = self.stack.items;
        var first = steps.len;
        while (steps[first - 1].cell != cell) first -= 1;
        first -= 1;
        var path: std.ArrayList(u32) = .empty;
        var at = first;
        for (steps[first..], first..) |step, i| {
            const id = self.nodes[step.cell / 2].id;
            if (path.items.len == 0 or path.getLast() != id) try path.append(self.arena, id);
            if (step.rule != null) at = i;
        }
        if (path.items.len > 1 and path.getLast() == path.items[0]) _ = path.pop();
        const n = steps[at].cell / 2;
        const rule = steps[at].rule.?;
        try self.dropped.put(self.arena, dropKey(n, rule), {});
        try self.issues.append(self.arena, .{ .axis = self.axis, .kind = .loop, .node = self.nodes[n].id, .rule = rule, .path = path.items });
        return at;
    }
};

/// Narrows `range` by one source. Returns by how much they disagree, or 0.
/// When they do, the range closes at its nearest end.
pub fn narrow(range: *Range, bound: SizeRule.Bound, value: f32) f32 {
    const v = @max(0, value);
    var apart: f32 = 0;
    if (bound != .at_most) {
        if (v > range.max) {
            apart = v - range.max;
            range.min = range.max;
        } else range.min = @max(range.min, v);
    }
    if (bound != .at_least and apart == 0) {
        if (v < range.min) {
            apart = range.min - v;
            range.max = range.min;
        } else range.max = @min(range.max, v);
    }
    return if (apart > 0.01) apart else 0;
}

// ── Tests ──────────────────────────────────────────────────────────

/// Static VNode trees can reject invalid rules while compiling. This
/// checks the same dependency edges as Plan, without a heap or text stack.
/// Dynamic trees still diagnose and drop bad rules during layout.
pub fn assertStatic(comptime root: types.VNode) void {
    if (comptime checkStatic(root)) |why| @compileError(why);
}

/// Return the first structural problem. This deliberately does not try
/// to predict contradictions or insufficient room at a particular size.
pub fn checkStatic(comptime root: types.VNode) ?[]const u8 {
    comptime {
        @setEvalBranchQuota(2_000_000);
        const n = staticCount(root);
        var graph: StaticGraph(n) = .{};
        graph.add(root);
        for (graph.nodes, 0..) |node, i| {
            if (graph.find(node.id) != i) return std.fmt.comptimePrint("Duplicate Viewport element {d}", .{node.id});
        }
        for ([_]Axis{ .width, .height }) |axis| {
            graph.state = @splat(.new);
            for (0..n * 2) |cell| {
                if (graph.visit(axis, cell, 0)) |problem| return problem;
            }
        }
        return null;
    }
}

fn staticCount(node: types.VNode) usize {
    var n: usize = 1;
    for (node.children) |child| n += staticCount(child);
    return n;
}

fn StaticGraph(comptime n: usize) type {
    return struct {
        nodes: [n]types.VNode = undefined,
        count: usize = 0,
        stack: [2 * n]usize = undefined,
        state: [2 * n]State = undefined,

        fn add(g: *@This(), node: types.VNode) void {
            g.nodes[g.count] = node;
            g.count += 1;
            for (node.children) |child| g.add(child);
        }

        fn find(g: *const @This(), id: u32) ?usize {
            for (g.nodes, 0..) |node, i| if (node.id == id) return i;
            return null;
        }

        fn visit(g: *@This(), axis: Axis, cell: usize, depth: usize) ?[]const u8 {
            const node = g.nodes[cell / 2];
            const format = std.fmt.comptimePrint;
            switch (g.state[cell]) {
                .done => return null,
                .open => {
                    var path: []const u8 = format("Viewport {s} loop", .{@tagName(axis)});
                    var start: usize = 0;
                    while (g.stack[start] != cell) start += 1;
                    var previous: ?u32 = null;
                    for (g.stack[start..depth]) |step| {
                        const id = g.nodes[step / 2].id;
                        if (id != previous) path = path ++ format(" -> {d}", .{id});
                        previous = id;
                    }
                    return path ++ format(" -> {d}", .{node.id});
                },
                .new => {},
            }
            g.state[cell] = .open;
            g.stack[depth] = cell;
            if (cell % 2 == 0) {
                if (axis.fixed(node) == null) {
                    for (node.children) |child| {
                        if (g.visit(axis, g.find(child.id).? * 2 + 1, depth + 1)) |problem| return problem;
                    }
                }
            } else {
                if (g.visit(axis, cell - 1, depth + 1)) |problem| return problem;
                for (allRules(node), 0..) |rule, i| {
                    if (!axis.has(rule)) continue;
                    if (!axis.valid(rule)) return format("Invalid {s} rule {d} on element {d}", .{ @tagName(axis), i, node.id });
                    const target = switch (rule.source) {
                        .units => continue,
                        .natural_of, .width_of, .height_of => |id| id,
                    };
                    const index = g.find(target) orelse return format("Element {d} {s} rule {d} names missing element {d}", .{ node.id, @tagName(axis), i, target });
                    const source = 2 * index + @as(usize, @intFromBool(rule.source != .natural_of));
                    if (g.visit(axis, source, depth + 1)) |problem| return problem;
                }
            }
            g.state[cell] = .done;
            return null;
        }
    };
}

const testing = std.testing;
const tree_mod = @import("../core/tree.zig");
const LayoutEngine = @import("layout.zig").LayoutEngine;
const VNode = types.VNode;

fn leaf(id: u32, content: []const u8, rules: []const SizeRule) VNode {
    return .{ .id = id, .node_type = .text, .props = .{ .content = content, .rules = rules }, .children = &.{} };
}

const Case = struct {
    arena: std.heap.ArenaAllocator,
    tree: types.RenderTree = undefined,
    engine: LayoutEngine,

    fn init() Case {
        return .{ .arena = .init(testing.allocator), .engine = .init(testing.allocator) };
    }
    fn deinit(self: *Case) void {
        self.engine.deinit();
        self.arena.deinit();
    }
    fn set(self: *Case, props: types.NodeProps, children: []VNode) !void {
        self.tree = tree_mod.createRenderTree(self.arena.allocator());
        try tree_mod.setTreeRoot(&self.tree, .{ .id = 1, .node_type = .box, .props = props, .children = children });
    }
    fn run(self: *Case, window: f32) ![]const Issue {
        var result = try self.engine.layout(self.tree.root.?, window, 100);
        result.deinit(testing.allocator);
        return self.engine.issues.items;
    }
    fn width(self: *Case, id: u32) f32 {
        return tree_mod.findById(&self.tree, id).?.computed_layout.?.width;
    }
};

// The embedded font is 6 wide per character.

test "a group shares its widest member's width, without a loop" {
    var c = Case.init();
    defer c.deinit();
    var kids = [_]VNode{
        leaf(2, "ab", &.{.{ .source = .{ .natural_of = 3 } }}),
        leaf(3, "abcdef", &.{.{ .source = .{ .natural_of = 2 } }}),
    };
    try c.set(.{ .direction = .row }, &kids);
    try testing.expectEqual(@as(usize, 0), (try c.run(300)).len);
    try testing.expectEqual(@as(f32, 36), c.width(2));
    try testing.expectEqual(@as(f32, 36), c.width(3));
}

test "several sources combine, with scale and offset" {
    var c = Case.init();
    defer c.deinit();
    var kids = [_]VNode{
        leaf(2, "abcdef", &.{}),
        leaf(3, "a", &.{
            .{ .source = .{ .units = 20 } },
            .{ .source = .{ .width_of = 2 }, .scale = 2, .add = 5 },
            .{ .bound = .at_most, .source = .{ .units = 60 } },
        }),
    };
    try c.set(.{ .direction = .row }, &kids);
    // At least 20, at least 77, at most 60: the last one loses.
    const issues = try c.run(300);
    try testing.expectEqual(@as(usize, 1), issues.len);
    try testing.expectEqual(Issue.Kind.contradiction, issues[0].kind);
    try testing.expectEqual(@as(?usize, 2), issues[0].rule);
    try testing.expectEqual(@as(f32, 17), issues[0].amount);
    try testing.expectEqual(@as(f32, 77), c.width(3));
}

test "a loop is found from the tree alone, and names its elements" {
    var c = Case.init();
    defer c.deinit();
    var kids = [_]VNode{
        leaf(2, "a", &.{.{ .source = .{ .width_of = 3 } }}),
        leaf(3, "b", &.{.{ .source = .{ .width_of = 4 } }}),
        leaf(4, "c", &.{.{ .source = .{ .width_of = 2 } }}),
    };
    try c.set(.{ .direction = .row }, &kids);
    const plan = (try Plan.build(c.arena.allocator(), c.tree.root.?)).?;
    try testing.expectEqual(@as(usize, 1), plan.issues.len);
    try testing.expectEqual(Issue.Kind.loop, plan.issues[0].kind);
    try testing.expectEqualSlices(u32, &.{ 2, 3, 4 }, plan.issues[0].path);
    // Every cell is still computed, once.
    try testing.expectEqual(@as(usize, 8), plan.order.len);
    var text: [200]u8 = undefined;
    try testing.expectEqualStrings(
        "Element 4: its width depends on itself (2 -> 3 -> 4 -> 2). Rule 0 was dropped.",
        try std.fmt.bufPrint(&text, "{f}", .{plan.issues[0]}),
    );
}

test "a loop through a container is found" {
    var c = Case.init();
    defer c.deinit();
    // The box fits its content, and the content follows the box.
    var inner = [_]VNode{leaf(3, "a", &.{.{ .source = .{ .width_of = 2 }, .add = 10 }})};
    var kids = [_]VNode{.{ .id = 2, .node_type = .box, .props = .{}, .children = &inner }};
    try c.set(.{ .direction = .row }, &kids);
    const plan = (try Plan.build(c.arena.allocator(), c.tree.root.?)).?;
    try testing.expectEqual(@as(usize, 1), plan.issues.len);
    try testing.expectEqualSlices(u32, &.{ 2, 3 }, plan.issues[0].path);
    // Giving the box its own width removes the loop.
    kids[0].props.width = .{ .number = 50 };
    try c.set(.{ .direction = .row }, &kids);
    try testing.expectEqual(@as(usize, 0), (try Plan.build(c.arena.allocator(), c.tree.root.?)).?.issues.len);
}

test "separate and self loops are each reported once" {
    var c = Case.init();
    defer c.deinit();
    var kids = [_]VNode{
        leaf(2, "a", &.{ .{ .source = .{ .width_of = 3 } }, .{ .source = .{ .width_of = 4 } } }),
        leaf(3, "b", &.{.{ .source = .{ .width_of = 2 } }}),
        leaf(4, "c", &.{.{ .source = .{ .width_of = 2 } }}),
        leaf(5, "d", &.{.{ .source = .{ .width_of = 5 } }}),
        leaf(6, "e", &.{.{ .source = .{ .width_of = 99 } }}),
    };
    try c.set(.{ .direction = .row }, &kids);
    const plan = (try Plan.build(c.arena.allocator(), c.tree.root.?)).?;
    var loops: usize = 0;
    for (plan.issues) |i| loops += @intFromBool(i.kind == .loop);
    try testing.expectEqual(@as(usize, 3), loops);
    try testing.expectEqual(Issue.Kind.missing_element, plan.issues[plan.issues.len - 1].kind);
    try testing.expectEqual(@as(usize, 12), plan.order.len);
}

test "too little room is reported with the amount, and the least width is found" {
    var c = Case.init();
    defer c.deinit();
    var kids = [_]VNode{
        leaf(2, "abcdefghij", &.{.{ .source = .{ .natural_of = 2 } }}),
        leaf(3, "some text that wraps", &.{}),
        leaf(4, "x", &.{.{ .source = .{ .units = 40 } }}),
    };
    try c.set(.{ .direction = .row, .gap = 10 }, &kids);
    try testing.expectEqual(@as(usize, 0), (try c.run(300)).len);
    // 60 + 40 + two gaps of 10 = 120. The text without rules gives way first.
    try testing.expectEqual(@as(usize, 0), (try c.run(130)).len);
    try testing.expectEqual(@as(f32, 60), c.width(2));
    try testing.expectEqual(@as(f32, 10), c.width(3));
    const issues = try c.run(100);
    try testing.expectEqual(@as(usize, 1), issues.len);
    try testing.expectEqual(Issue.Kind.too_narrow, issues[0].kind);
    try testing.expectEqual(@as(f32, 20), issues[0].amount);
    try testing.expectEqual(@as(?f32, 120), try c.engine.leastWidth(c.tree.root.?, 100, 1000));
}

test "rules reach ancestors" {
    var c = Case.init();
    defer c.deinit();
    var inner = [_]VNode{leaf(3, "a", &.{.{ .source = .{ .units = 70 } }})};
    var kids = [_]VNode{
        .{ .id = 2, .node_type = .box, .props = .{ .padding = .{ .uniform = 5 } }, .children = &inner },
        leaf(4, "b", &.{.{ .bound = .equal, .source = .{ .width_of = 2 } }}),
    };
    try c.set(.{ .direction = .row }, &kids);
    try testing.expectEqual(@as(usize, 0), (try c.run(300)).len);
    try testing.expectEqual(@as(f32, 80), c.width(2));
    try testing.expectEqual(@as(f32, 80), c.width(4));
}

test "random rules: every cell once, after everything it reads" {
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    for (0..300) |_| {
        var c = Case.init();
        defer c.deinit();
        const a = c.arena.allocator();
        const boxes = try a.alloc(VNode, 4);
        for (boxes, 0..) |*box, b| {
            const kids = try a.alloc(VNode, 3);
            for (kids, 0..) |*kid, k| kid.* = leaf(@intCast(10 * (b + 1) + k), "ab", try randomRules(a, random));
            box.* = .{ .id = @intCast(b + 2), .node_type = .box, .props = .{ .rules = try randomRules(a, random) }, .children = kids };
        }
        try c.set(.{ .direction = .row }, boxes);
        const plan = try Plan.build(a, c.tree.root.?) orelse continue;
        const at = try a.alloc(?usize, plan.nodes.len * 2);
        @memset(at, null);
        for (plan.order, 0..) |cell, i| {
            try testing.expect(at[cell] == null);
            at[cell] = i;
        }
        for (plan.nodes, 0..) |node, n| {
            const own = at[n * 2 + 1].?;
            try testing.expect(at[n * 2].? < own);
            for (node.children.items) |child| {
                try testing.expect(at[plan.index.get(child.id).? * 2 + 1].? < at[n * 2].?);
            }
            for (node.extra.rules orelse &.{}, 0..) |rule, r| {
                if (plan.isDropped(n, r)) continue;
                if (sourceCell(&plan.index, rule.source)) |source| try testing.expect(at[source].? < own);
            }
        }
        _ = try c.run(200);
    }
}

fn randomRules(a: Allocator, random: std.Random) ![]const SizeRule {
    const rules = try a.alloc(SizeRule, random.uintLessThan(usize, 3));
    for (rules) |*rule| {
        const id: u32 = if (random.boolean()) random.intRangeAtMost(u32, 1, 5) else 10 * random.intRangeAtMost(u32, 1, 4) + random.uintLessThan(u32, 3);
        rule.* = .{
            .bound = random.enumValue(SizeRule.Bound),
            .source = if (random.boolean()) .{ .width_of = id } else .{ .natural_of = id },
        };
    }
    return rules;
}

test "height follows actual text width and propagates through container padding" {
    var c = Case.init();
    defer c.deinit();
    var wrapped = [_]VNode{leaf(3, "abcdef", &.{})};
    var kids = [_]VNode{
        .{ .id = 2, .node_type = .box, .props = .{ .flex = 1, .padding = .{ .uniform = 2 } }, .children = &wrapped },
        leaf(4, "a", &.{}),
    };
    kids[1].props.width = .{ .number = 10 };
    kids[1].props.rules = &.{.{ .axis = .height, .bound = .equal, .source = .{ .natural_of = 2 } }};
    try c.set(.{ .direction = .row, .@"align" = .start }, &kids);
    try testing.expectEqual(0, (try c.run(50)).len);
    try testing.expectEqual(16, tree_mod.findById(&c.tree, 4).?.computed_layout.?.height);
    try testing.expectEqual(0, (try c.run(32)).len);
    try testing.expectEqual(28, tree_mod.findById(&c.tree, 4).?.computed_layout.?.height);
    try testing.expectEqual(@as(?f32, 28), try c.engine.leastHeight(c.tree.root.?, 32, 256));
}

test "column height shortages, contradictions, loops and wrong-axis sources" {
    var c = Case.init();
    defer c.deinit();
    var kids = [_]VNode{ leaf(2, "a", &.{}), leaf(3, "b", &.{}), leaf(4, "c", &.{}) };
    kids[0].props.rules = &.{.{ .axis = .height, .source = .{ .units = 60 } }};
    kids[1].props.rules = &.{.{ .axis = .height, .source = .{ .height_of = 2 }, .scale = 0.75 }};
    try c.set(.{ .gap = 4 }, &kids);
    const shortage = try c.run(100);
    try testing.expectEqual(1, shortage.len);
    try testing.expectEqual(Issue.Kind.too_short, shortage[0].kind);
    try testing.expectEqual(Axis.height, shortage[0].axis);
    try testing.expectEqual(@as(f32, 13), shortage[0].amount);
    try testing.expectEqual(@as(?f32, 113), try c.engine.leastHeight(c.tree.root.?, 100, 240));
    kids[0].props.rules = &.{.{ .axis = .height, .source = .{ .height_of = 3 } }};
    kids[2].props.rules = &.{
        .{ .axis = .height, .source = .{ .width_of = 2 } },
        .{ .axis = .height, .source = .{ .units = 20 } },
        .{ .axis = .height, .bound = .at_most, .source = .{ .units = 10 } },
    };
    try c.set(.{}, &kids);
    const issues = try c.run(100);
    try testing.expectEqual(3, issues.len);
    try testing.expectEqual(Issue.Kind.loop, issues[0].kind);
    try testing.expectEqualSlices(u32, &.{ 2, 3 }, issues[0].path);
    try testing.expectEqual(Issue.Kind.invalid_rule, issues[1].kind);
    try testing.expectEqual(Issue.Kind.contradiction, issues[2].kind);
    for (issues) |issue| try testing.expectEqual(Axis.height, issue.axis);
}

test "flex respects rule floors and redistributes room left by ceilings" {
    var c = Case.init();
    defer c.deinit();
    var kids = [_]VNode{ leaf(2, "a", &.{.{ .source = .{ .units = 80 } }}), leaf(3, "b", &.{}) };
    for (&kids) |*k| k.props.flex = 1;
    try c.set(.{ .direction = .row }, &kids);
    try testing.expectEqual(0, (try c.run(100)).len);
    try testing.expectEqual(80, c.width(2));
    try testing.expectEqual(20, c.width(3));
    kids[0].props.rules = &.{.{ .bound = .at_most, .source = .{ .units = 30 } }};
    try c.set(.{ .direction = .row }, &kids);
    try testing.expectEqual(0, (try c.run(100)).len);
    try testing.expectEqual(30, c.width(2));
    try testing.expectEqual(70, c.width(3));
}

test "static check validates both axes without a renderer" {
    comptime {
        var kids = [_]VNode{ leaf(2, "a", &.{}), leaf(3, "b", &.{}) };
        const root = VNode{ .id = 1, .node_type = .box, .props = .{}, .children = &kids };
        kids[0].props.rules = &.{.{ .axis = .height, .source = .{ .height_of = 3 } }};
        kids[1].props.rules = &.{.{ .axis = .height, .source = .{ .natural_of = 2 } }};
        assertStatic(root);
        kids[1].props.rules = &.{.{ .axis = .height, .source = .{ .height_of = 2 } }};
        if (!std.mem.eql(u8, checkStatic(root).?, "Viewport height loop -> 2 -> 3 -> 2")) @compileError("missing height path");
        kids[1].props.rules = &.{.{ .source = .{ .width_of = 1 } }};
        if (checkStatic(root) == null) @compileError("missing ancestor loop");
    }
}
