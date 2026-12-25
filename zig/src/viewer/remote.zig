//! A viewer for an app in another process (specs/remote.md).
//!
//! It applies what the app sends, lays it out with the same engine the app
//! uses, and runs the viewer's part of input: hit testing, hover, press,
//! focus and text editing (protocol.md §6). What that changes goes back as
//! cell updates. What a control does is the app's business.
//!
//! Nothing from the app is trusted: sizes and counts are bounded, and a
//! message that does not fit is an error. After an error the connection is of
//! no more use.
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const encoding = @import("../core/encoding.zig");
const wire = @import("../core/wire.zig");
const tree_mod = @import("../core/tree.zig");
const clone = @import("../core/props.zig").clone;
const RawObject = @import("../core/expr.zig").RawObject;
const embedded = @import("embedded.zig");
const interaction = @import("interaction.zig");
const core_mod = @import("viewer_core.zig");
const TextStack = @import("text_stack.zig").TextStack;
const remote = @import("../source/remote.zig");
const Timer = @import("../core/platform.zig").Timer;
const Node = types.RenderNode;

/// Far more than a component app has on screen at once.
pub const MAX_NODES = 100_000;
const MAX_LOOKS = 1 << 14;
const MAX_SLOTS = 1 << 14;
/// Larger numbers than this are not sizes of anything.
const MAX_NUMBER = 1e9;

pub const Screen = struct {
    gpa: Allocator,
    viewer: embedded.Viewer,
    decoder: encoding.Decoder = .{ .max_elements = MAX_NODES },
    /// The looks received since the last TREE.
    looks: std.heap.ArenaAllocator,
    /// The tree as the app sent it. It is copied to the other arena after
    /// each change, which drops what is no longer used.
    trees: [2]std.heap.ArenaAllocator,
    current: u1 = 0,
    tree: types.RenderTree,
    /// The laid-out copy of it, and what was made while drawing it.
    shown: std.heap.ArenaAllocator,
    drawn: std.heap.ArenaAllocator,
    /// Null until there is a tree. Valid until the next `apply` or `show`.
    frame: ?embedded.Frame = null,
    width: u32,
    height: u32,
    stack: ?*const TextStack = null,
    opened: std.ArrayList(struct { id: u32, before: ?u32 }) = .empty,
    /// Where scroll areas were asked to go, and the places asked on the way.
    asked: std.AutoHashMapUnmanaged(u32, Asked) = .empty,
    /// Cell writes waiting to be sent.
    writes: std.ArrayList(types.CellUpdateWire) = .empty,
    waiting: std.heap.ArenaAllocator,
    errors: std.ArrayList(types.ErrorMessage) = .empty,
    /// Only what the user does is reported, not what a patch moves.
    listening: bool = false,
    failed: ?anyerror = null,
    seq: u64 = 0,
    /// Time spent so far, for profiling.
    decode_ns: u64 = 0,
    apply_ns: u64 = 0,
    layout_ns: u64 = 0,

    const Asked = struct {
        history: [16][2]f32 = undefined,
        len: usize = 0,

        fn last(self: *const Asked) [2]f32 {
            return self.history[self.len - 1];
        }

        fn add(self: *Asked, at: [2]f32) void {
            if (self.len == self.history.len) {
                std.mem.copyForwards([2]f32, self.history[0 .. self.len - 1], self.history[1..]);
                self.len -= 1;
            }
            self.history[self.len] = at;
            self.len += 1;
        }
    };

    pub fn init(gpa: Allocator, width: u32, height: u32) !Screen {
        return .{
            .gpa = gpa,
            .viewer = try embedded.Viewer.init(gpa),
            .looks = .init(gpa),
            .trees = .{ .init(gpa), .init(gpa) },
            .tree = tree_mod.createRenderTree(gpa),
            .shown = .init(gpa),
            .drawn = .init(gpa),
            .waiting = .init(gpa),
            .width = width,
            .height = height,
        };
    }

    pub fn deinit(self: *Screen) void {
        self.viewer.deinit();
        for (&self.trees) |*a| a.deinit();
        self.looks.deinit();
        self.shown.deinit();
        self.drawn.deinit();
        self.waiting.deinit();
        self.writes.deinit(self.gpa);
        self.errors.deinit(self.gpa);
        self.opened.deinit(self.gpa);
        self.asked.deinit(self.gpa);
    }

    // ── From the app ───────────────────────────────────────────────

    /// Take one message. A tree or patch is laid out at once, so that focus
    /// follows every change, as it does in the app.
    pub fn apply(self: *Screen, header: types.FrameHeader, payload: []const u8) !void {
        if (try self.update(header, payload)) try self.show();
    }

    /// `apply` without the layout, for profiling. True if one is due.
    pub fn update(self: *Screen, header: types.FrameHeader, payload: []const u8) !bool {
        switch (header.msg_type) {
            .tree, .patch, .define, .subscribe, .schema, .data, .error_msg => {},
            else => return error.Unexpected,
        }
        // The message and what comes of it share an arena until it is copied.
        const next = self.current +% 1;
        if (header.msg_type == .tree) {
            _ = self.looks.reset(.retain_capacity);
            self.decoder.looks = .empty;
        }
        const timer: Timer = .start();
        self.decoder.keep = self.looks.allocator();
        var message: std.heap.ArenaAllocator = .init(self.gpa);
        defer message.deinit();
        const msg = try self.decoder.decode(message.allocator(), header.msg_type, payload);
        if (self.decoder.looks.items.len > MAX_LOOKS) return error.TooLarge;
        const decoded = timer.read();
        self.decode_ns += decoded;
        defer self.apply_ns += timer.read() - decoded;
        self.bind();
        switch (msg) {
            .tree => |m| {
                _ = self.trees[next].reset(.retain_capacity);
                const a = self.trees[next].allocator();
                var count: usize = 0;
                try check(m.root, 1, &count);
                var tree = tree_mod.createRenderTree(a);
                var scratch = tree_mod.createRenderTree(message.allocator());
                try tree_mod.setTreeRoot(&scratch, m.root);
                tree.root = try copy(a, scratch.root.?, &tree.node_index, true);
                self.tree = tree;
                self.current = next;
                return true;
            },
            .patch => |m| {
                try self.patch(message.allocator(), m.ops);
                // Copy what is left, with its text, out of the message.
                _ = self.trees[next].reset(.retain_capacity);
                const a = self.trees[next].allocator();
                var tree = tree_mod.createRenderTree(a);
                if (self.tree.root) |root| tree.root = try copy(a, root, &tree.node_index, true);
                if (tree.node_index.count() > MAX_NODES) return error.TooLarge;
                self.tree = tree;
                self.current = next;
                return true;
            },
            .define => |m| {
                if (self.viewer.core.slots.count() >= MAX_SLOTS) return error.TooLarge;
                _ = try self.viewer.core.handleDefine(m.slot, m.value);
                return true;
            },
            .subscribe => |m| {
                if (m.subscriptions.len > 64) return error.TooLarge;
                var subs: [64]core_mod.Subscription = undefined;
                for (m.subscriptions, subs[0..m.subscriptions.len]) |s, *to| to.* = .{ .slot = s.slot, .max_rate_hz = null, .debounce_ms = null, .coalesce = if (s.coalesce == .latest) .latest else .batch, .attach = &.{} };
                self.listening = true;
                defer self.listening = false;
                try self.viewer.core.handleSubscribe(subs[0..m.subscriptions.len], m.unsubscribe);
                return false;
            },
            // Component apps send no data records. A full viewer keeps them.
            else => return false,
        }
    }

    fn patch(self: *Screen, a: Allocator, ops: []const types.PatchOp) !void {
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
                try check(c.node, at + 1, &count);
                if (self.tree.node_index.count() + countV(c.node) > MAX_NODES) return error.TooLarge;
            }
            if (op.replace) |r| try check(r, at, &count);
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

    /// Lay out the tree and bring focus and presses in line with it. The same
    /// as `Host.finish` does in the app.
    pub fn show(self: *Screen) !void {
        const root = self.tree.root orelse {
            self.frame = null;
            return;
        };
        const timer: Timer = .start();
        defer self.layout_ns += timer.read();
        self.bind();
        self.frame = null;
        _ = self.shown.reset(.retain_capacity);
        const a = self.shown.allocator();
        var f = self.viewer.begin(a, self.stack, @floatFromInt(self.width), @floatFromInt(self.height));
        f.tree.root = try copy(a, root, &f.tree.node_index, false);
        try f.arrange(f.tree.root.?, f.size);
        self.frame = f;

        const router = f.router(0);
        const core = &self.viewer.core;
        const before = core.focus_node;
        var restore: ?u32 = null;
        var i = self.opened.items.len;
        while (i > 0) {
            i -= 1;
            const old = self.opened.items[i];
            for (f.layers.items) |layer| {
                if (layer.owner != null and layer.root.id == old.id) break;
            } else {
                restore = old.before;
                _ = self.opened.orderedRemove(i);
            }
        }
        if (before != null and f.tree.node_index.contains(before.?)) restore = null;
        try router.reconcile();
        if (restore) |id| if (f.tree.node_index.contains(id)) try router.focus(id, core.modality == .keyboard);
        for (f.layers.items) |layer| {
            if (layer.owner == null or layer.root.flags().pass_through) continue;
            for (self.opened.items) |old| {
                if (old.id == layer.root.id) break;
            } else {
                try self.opened.append(self.gpa, .{ .id = layer.root.id, .before = restore orelse before });
                if (layer.root.flags().modal) try router.enter(layer.root.id);
            }
        }
    }

    /// Move the focus where the app wants it. The protocol has no message for
    /// this yet (specs/remote.md), so only tests call it.
    pub fn focus(self: *Screen, id: ?u32, select_all: bool) !void {
        const f = if (self.frame) |*f| f else return;
        self.bind();
        const core = &self.viewer.core;
        try f.router(0).focus(id, core.modality == .keyboard);
        if (id) |wanted| if (core.editorFor(wanted)) |ed| {
            if (select_all) ed.selectAll() else ed.select(ed.current.text.len, ed.current.text.len);
        };
    }

    // ── From the user ──────────────────────────────────────────────

    /// What a window or page reports, as `Host.Event` has it.
    pub fn input(self: *Screen, event: interaction.Event) !interaction.Result {
        const f = if (self.frame) |*f| f else return .{};
        self.bind();
        self.listening = true;
        defer self.listening = false;
        const result = try f.router(0).dispatch(event);
        if (event == .cancel_pointer) {
            // Releases the press in the app, away from everything.
            try self.write(.pointer_position, &.{
                .{ .key = "x", .value = .{ .number = -1 } },   .{ .key = "y", .value = .{ .number = -1 } },
                .{ .key = "target", .value = .null_val },      .{ .key = "buttons", .value = .{ .number = 0 } },
            });
        }
        if (self.failed) |err| return err;
        if (result.edited) |id| {
            // The value is now the user's, until the app says otherwise.
            const value = f.tree.node_index.get(id).?.props.value orelse "";
            if (self.tree.node_index.get(id)) |n| try n.setEditedValue(value);
            self.listening = false;
            try self.show();
        }
        return result;
    }

    /// The wheel or a finger moved what is under the pointer by this much, x
    /// then y. The app owns what is built, so this asks for it. The position
    /// asked counts from what was already asked, so that nothing is lost
    /// while the answers are on their way.
    pub fn scroll(self: *Screen, dx: f32, dy: f32) !void {
        const f = if (self.frame) |*f| f else return;
        const x, const y = self.viewer.core.pointer orelse return;
        const layer = f.router(0).layerAt(x, y) orelse return;
        var under: std.ArrayList(*Node) = .empty;
        defer under.deinit(self.gpa);
        try beneath(self.gpa, f.layers.items[layer].root, x, y, &under);
        var by = [2]f32{ dx, dy };
        var i = under.items.len;
        while (i > 0 and (by[0] != 0 or by[1] != 0)) {
            i -= 1;
            const node = under.items[i];
            if (node.node_type != .scroll) continue;
            const shown = remote.offsets(node);
            const limit = limits(node);
            const slot = try self.asked.getOrPut(self.gpa, node.id);
            if (!slot.found_existing) slot.value_ptr.* = .{};
            const asked = slot.value_ptr;
            // The app has answered an earlier request, or moved by itself.
            var at = asked.len;
            while (at > 0 and !near(asked.history[at - 1], shown)) at -= 1;
            if (at == 0) asked.len = 0 else {
                std.mem.copyForwards([2]f32, asked.history[0 .. asked.len - at + 1], asked.history[at - 1 .. asked.len]);
                asked.len -= at - 1;
            }
            if (asked.len == 0) asked.add(shown);
            const base = asked.last();
            var to = base;
            for (0..2) |axis| if (by[axis] != 0) {
                const want = std.math.clamp(base[axis] + by[axis], 0, limit[axis]);
                if (want == base[axis]) continue;
                to[axis] = want;
                by[axis] = 0;
            };
            if (near(to, base)) continue;
            asked.add(to);
            self.listening = true;
            defer self.listening = false;
            self.bind();
            try self.write(.scroll_position, &.{
                .{ .key = "target", .value = .{ .number = @floatFromInt(node.id) } },
                .{ .key = "scrollTop", .value = .{ .number = to[1] } },
                .{ .key = "scrollLeft", .value = .{ .number = to[0] } },
            });
            if (self.failed) |err| return err;
        }
    }

    /// The window has a new size. Returns the ENV to send.
    pub fn resize(self: *Screen, width: u32, height: u32, out: *std.ArrayList(u8)) !void {
        self.width = width;
        self.height = height;
        try self.environment(out);
        try self.show();
    }

    pub fn environment(self: *Screen, out: *std.ArrayList(u8)) !void {
        try self.frameOf(.{ .env = .{ .env_info = .{
            .size_unit = .px,
            .display_width = self.width,
            .display_height = self.height,
            // App and viewer must measure text the same way.
            .text_metrics = .canonical,
        } } }, out);
    }

    pub fn setDark(self: *Screen, dark: bool) !void {
        self.bind();
        try self.viewer.setDark(dark);
        self.listening = true;
        defer self.listening = false;
        try self.viewer.core.setPreference(remote.cells.scheme, .{ .string = if (dark) "dark" else "light" }, 0);
        if (self.failed) |err| return err;
    }

    // ── To the app ─────────────────────────────────────────────────

    /// Append an UPDATE with everything written since the last call, and any
    /// errors to report.
    pub fn flush(self: *Screen, out: *std.ArrayList(u8)) !void {
        if (self.writes.items.len > 0) try self.frameOf(.{ .update = .{ .updates = self.writes.items } }, out);
        for (self.errors.items) |e| try self.frameOf(.{ .error_msg = e }, out);
        self.writes.clearRetainingCapacity();
        self.errors.clearRetainingCapacity();
        _ = self.waiting.reset(.retain_capacity);
    }

    fn frameOf(self: *Screen, msg: encoding.WireMessage, out: *std.ArrayList(u8)) !void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var encoder: encoding.Encoder = .init(self.gpa);
        defer encoder.deinit();
        const payload = try encoder.encode(arena.allocator(), msg);
        self.seq += 1;
        try out.appendSlice(self.gpa, &wire.encodeHeader(msg.messageType(), @intCast(payload.len), 0, self.seq));
        try out.appendSlice(self.gpa, payload);
    }

    fn write(self: *Screen, cell: @import("../core/slots.zig").InputCell, fields: []const @import("../core/expr.zig").RawField) !void {
        try self.viewer.core.writeCell(@intFromEnum(cell), fields, 0);
    }

    fn bind(self: *Screen) void {
        self.viewer.core.emit_fn = emitted;
        self.viewer.core.emit_ctx = self;
    }

    fn emitted(ctx: ?*anyopaque, msg: core_mod.OutMessage) void {
        const self: *Screen = @ptrCast(@alignCast(ctx.?));
        self.keep(msg) catch |err| {
            self.failed = err;
        };
    }

    fn keep(self: *Screen, msg: core_mod.OutMessage) !void {
        const a = self.waiting.allocator();
        switch (msg) {
            .update => |list| if (self.listening) for (list) |u| {
                try self.writes.append(self.gpa, .{ .slot = u.slot, .value = .{ .raw = try u.value.clone(a) }, .seq = @truncate(u.seq) });
            },
            .error_msg => |e| if (self.errors.items.len < 16) {
                try self.errors.append(self.gpa, .{ .code = e.code, .message = try a.dupe(u8, e.message), .slot = e.slot });
            },
        }
    }

    // ── What is shown ──────────────────────────────────────────────

    pub fn snapshot(self: *Screen) !embedded.Snapshot {
        var f = self.frame orelse return error.NothingShown;
        _ = self.drawn.reset(.retain_capacity);
        f.arena = self.drawn.allocator();
        return f.snapshot();
    }

    /// Valid until the next call of this, `snapshot`, `apply` or `show`.
    pub fn drawList(self: *Screen, scale: f32) !embedded.DrawList {
        var f = self.frame orelse return error.NothingShown;
        _ = self.drawn.reset(.retain_capacity);
        f.arena = self.drawn.allocator();
        return f.drawList(scale);
    }
};

/// A copy in `a`, listed in `index`. A deep one has its own text and looks;
/// otherwise it borrows them, for layout to work on.
fn copy(a: Allocator, src: *const Node, index: *std.AutoHashMap(u32, *Node), deep: bool) Allocator.Error!*Node {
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

/// Bounds on what arrives: depth, number, and numbers that make sense.
fn check(node: types.VNode, depth: usize, count: *usize) error{ TooDeep, TooLarge, BadValue }!void {
    if (depth > encoding.max_tree_depth) return error.TooDeep;
    count.* += 1;
    if (count.* > 4 * MAX_NODES) return error.TooLarge;
    if (!sane(node.props)) return error.BadValue;
    for (node.children) |child| try check(child, depth + 1, count);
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

fn near(a: [2]f32, b: [2]f32) bool {
    return @abs(a[0] - b[0]) < 0.5 and @abs(a[1] - b[1]) < 0.5;
}

/// The elements under a point, outermost first.
fn beneath(a: Allocator, node: *Node, x: f32, y: f32, out: *std.ArrayList(*Node)) !void {
    const r = node.computed_layout orelse return;
    const over = x >= r.x and y >= r.y and x < r.x + r.width and y < r.y + r.height;
    if (over) try out.append(a, node) else if (node.node_type == .scroll) return;
    for (node.children.items) |child| try beneath(a, child, x, y, out);
}

/// How far a scroll area can go, x then y.
fn limits(node: *const Node) [2]f32 {
    const r = node.computed_layout orelse return .{ 0, 0 };
    var size = [2]f32{ 0, 0 };
    if (node.extra.extent) |e| size = .{ e.width, e.height };
    const at = remote.offsets(node);
    for (node.children.items) |child| {
        const c = child.computed_layout orelse continue;
        if (node.extra.extent != null) break;
        size[0] = @max(size[0], c.x + c.width - r.x + at[0]);
        size[1] = @max(size[1], c.y + c.height - r.y + at[1]);
    }
    return .{ @max(0, size[0] - r.width), @max(0, size[1] - r.height) };
}
