//! The tree of an app elsewhere, kept up to date from its messages. A viewer
//! shows it (remote.zig), and a proxy puts it in its own (source/proxy.zig).
//!
//! Nothing from the app is trusted: sizes and counts are bounded, and a
//! message that does not fit is an error, after which this is of no more use.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const encoding = @import("../core/encoding.zig");
const tree_mod = @import("../core/tree.zig");
const clone = @import("../core/props.zig").clone;
const remote = @import("../source/remote.zig");
const Timer = @import("../core/platform.zig").Timer;
const Node = types.RenderNode;

/// Far more than a component app has on screen at once.
pub const MAX_NODES = 100_000;
const MAX_LOOKS = 1 << 14;
/// Larger numbers than this are not sizes of anything.
pub const MAX_NUMBER = 1e9;

pub const Mirror = struct {
    gpa: Allocator,
    decoder: encoding.Decoder = .{ .max_elements = MAX_NODES },
    /// How many elements there may be, and how deep.
    max_nodes: usize = MAX_NODES,
    max_depth: usize = encoding.max_tree_depth,
    /// The looks received since the last TREE.
    looks: std.heap.ArenaAllocator,
    /// The tree as the app sent it. It is copied to the other arena after
    /// each change, which drops what is no longer used.
    trees: [2]std.heap.ArenaAllocator,
    current: u1 = 0,
    tree: types.RenderTree,
    /// Time spent so far, for profiling.
    decode_ns: u64 = 0,
    apply_ns: u64 = 0,

    pub fn init(gpa: Allocator) Mirror {
        return .{ .gpa = gpa, .looks = .init(gpa), .trees = .{ .init(gpa), .init(gpa) }, .tree = tree_mod.createRenderTree(gpa) };
    }

    pub fn deinit(self: *Mirror) void {
        for (&self.trees) |*a| a.deinit();
        self.looks.deinit();
    }

    /// Take a message. A tree or patch is in `tree` afterwards. What is returned
    /// lives as long as `a` and `payload`.
    pub fn receive(self: *Mirror, a: Allocator, kind: types.MessageType, payload: []const u8) !encoding.WireMessage {
        const next = self.current +% 1;
        if (kind == .tree) {
            _ = self.looks.reset(.retain_capacity);
            self.decoder.looks = .empty;
        }
        const timer: Timer = .start();
        self.decoder.keep = self.looks.allocator();
        const msg = try self.decoder.decode(a, kind, payload);
        if (self.decoder.looks.items.len > MAX_LOOKS) return error.TooLarge;
        const decoded = timer.read();
        self.decode_ns += decoded;
        defer self.apply_ns += timer.read() - decoded;
        switch (msg) {
            .tree => |m| {
                _ = self.trees[next].reset(.retain_capacity);
                const to = self.trees[next].allocator();
                var count: usize = 0;
                try self.check(m.root, 1, &count);
                var tree = tree_mod.createRenderTree(to);
                var scratch = tree_mod.createRenderTree(a);
                try tree_mod.setTreeRoot(&scratch, m.root);
                tree.root = try copy(to, scratch.root.?, &tree.node_index, true);
                self.tree = tree;
                self.current = next;
            },
            .patch => |m| if (m.ops.len > 0) {
                try self.patch(a, m.ops);
                // Copy what is left, with its text, out of the message.
                _ = self.trees[next].reset(.retain_capacity);
                const to = self.trees[next].allocator();
                var tree = tree_mod.createRenderTree(to);
                if (self.tree.root) |root| tree.root = try copy(to, root, &tree.node_index, true);
                if (tree.node_index.count() > self.max_nodes) return error.TooLarge;
                self.tree = tree;
                self.current = next;
            },
            else => {},
        }
        return msg;
    }

    fn patch(self: *Mirror, a: Allocator, ops: []const types.PatchOp) !void {
        const root = self.tree.root orelse return error.BadPatch;
        // How deep each element is, so that patch after patch cannot nest them
        // without end: layout and drawing recurse.
        var depth: std.AutoHashMapUnmanaged(u32, u16) = .empty;
        try depths(a, root, 1, &depth);
        var count: usize = depth.count();
        for (ops) |op| {
            if (!self.tree.node_index.contains(op.target)) return error.BadPatch;
            const at = depth.get(op.target) orelse return error.BadPatch;
            if (op.set) |set| if (!sane(set)) return error.BadValue;
            if (op.children_insert) |c| {
                try self.check(c.node, at + 1, &count);
                if (self.tree.node_index.count() + countV(c.node) > self.max_nodes) return error.TooLarge;
            }
            if (op.replace) |r| try self.check(r, at, &count);
            if (!try tree_mod.applyPatch(&self.tree, op)) return error.BadPatch;
            if (op.set) |set| {
                // Set empty to take it away (`remote.clearable`).
                const node = self.tree.node_index.get(op.target).?;
                inline for (remote.clearable) |name| if (@field(set, name)) |v| {
                    if (v.len == 0) @field(node.props, name) = null;
                };
            }
            if (op.children_insert) |c| try depths(a, self.tree.node_index.get(c.node.id).?, at + 1, &depth);
            if (op.replace) |r| try depths(a, self.tree.node_index.get(r.id).?, at, &depth);
        }
    }

    /// Bounds on what arrives: depth, number, and numbers that make sense.
    fn check(self: *const Mirror, node: types.VNode, depth: usize, count: *usize) error{ TooDeep, TooLarge, BadValue }!void {
        if (depth > self.max_depth) return error.TooDeep;
        count.* += 1;
        if (count.* > 4 * MAX_NODES) return error.TooLarge;
        if (!sane(node.props)) return error.BadValue;
        for (node.children) |child| try self.check(child, depth + 1, count);
    }
};

/// A copy in `a`, listed in `index`. A deep one has its own text and looks;
/// otherwise it borrows them, for layout to work on.
pub fn copy(a: Allocator, src: *const Node, index: *std.AutoHashMap(u32, *Node), deep: bool) Allocator.Error!*Node {
    const out = try a.create(Node);
    out.* = .{ .id = src.id, .node_type = src.node_type, .props = src.props, .look = src.look, .extra = src.extra, .children = .empty, .computed_layout = null, .allocator = a };
    if (deep) {
        out.props = try clone(a, src.props);
        if (src.look != &types.no_look) {
            const look = try a.create(types.Look);
            look.* = try clone(a, src.look.*);
            out.look = look;
        }
        if (src.extra != &types.no_extra) {
            const extra = try a.create(types.Extra);
            extra.* = try clone(a, src.extra.*);
            out.extra = extra;
        }
    }
    try index.put(out.id, out);
    try out.children.ensureTotalCapacityPrecise(a, src.children.items.len);
    for (src.children.items) |child| out.children.appendAssumeCapacity(try copy(a, child, index, deep));
    return out;
}

fn depths(a: Allocator, node: *const Node, at: u16, out: *std.AutoHashMapUnmanaged(u32, u16)) Allocator.Error!void {
    try out.put(a, node.id, at);
    for (node.children.items) |child| try depths(a, child, at + 1, out);
}

fn countV(node: types.VNode) usize {
    var n: usize = 1;
    for (node.children) |child| n += countV(child);
    return n;
}

/// Every number in it is finite and not absurd. Layout turns them into
/// integers, which is undefined for some floats.
fn sane(v: anytype) bool {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .float => return std.math.isFinite(v) and @abs(v) <= MAX_NUMBER,
        .optional => return if (v) |x| sane(x) else true,
        .pointer => |p| {
            if (p.child != u8 and p.child != []const u8) for (v) |x| if (!sane(x)) return false;
            return true;
        },
        .array => {
            for (v) |x| if (!sane(x)) return false;
            return true;
        },
        .@"struct" => |s| {
            inline for (s.fields) |f| if (!sane(@field(v, f.name))) return false;
            return true;
        },
        .@"union" => return switch (v) {
            inline else => |x| sane(x),
        },
        else => return true,
    }
}
