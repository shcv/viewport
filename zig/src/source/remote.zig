//! The app side of a viewer in another process (specs/remote.md).
//!
//! `Sender` compares each finished frame with what the viewer already has and
//! writes the TREE or PATCH that brings it up to date. `Session` drives a
//! `Host` from the cell updates that come back.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Widths = @import("../viewer/widths.zig").Widths;
const types = @import("../core/types.zig");
const encoding = @import("../core/encoding.zig");
const clone = @import("../core/props.zig").clone;
const slots = @import("../core/slots.zig");
const CellValue = @import("../core/expr.zig").CellValue;
const RawObject = @import("../core/expr.zig").RawObject;
const embedded = @import("../viewer/embedded.zig");
const controls = @import("controls.zig");
const Timer = @import("../core/platform.zig").Timer;
const ui_mod = @import("ui.zig");
const Host = ui_mod.Host;
const UNKEYED = ui_mod.UNKEYED;
const Element = types.RenderNode;

/// Looks are kept on both sides until the next TREE. An app that makes a new
/// look in every frame would grow them for ever, so start over at this many.
const MAX_LOOKS = 2048;

/// How far beyond what shows an app builds long lists for a viewer elsewhere,
/// unless it says otherwise. The viewer asks for more when it needs it.
pub const AHEAD = 256;
/// The most that it can ask for, in windows.
const MAX_AHEAD = 4;

/// An element as the viewer has it.
const Node = struct {
    /// Its ID on the wire. That of a keyed element is the app's own.
    id: u32,
    app: u32,
    kind: types.NodeType,
    own: types.Own,
    look: *const types.Look,
    extra: *const types.Extra,
    children: []*Node = &.{},
    /// While a frame is compared: what it continues, and whether that has
    /// been claimed.
    old: ?*Node = null,
    taken: bool = false,
};

pub const Sender = struct {
    gpa: Allocator,
    /// One holds what was sent, and the other the frame being compared.
    arenas: [2]std.heap.ArenaAllocator,
    current: u1 = 0,
    root: ?*Node = null,
    by_wire: std.AutoHashMapUnmanaged(u32, *Node) = .empty,
    by_app: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    encoder: encoding.Encoder,
    next_unkeyed: u32 = UNKEYED,
    session: u64 = 1,
    seq: u64 = 0,
    /// Send everything every time, to compare against (profiling only).
    whole: bool = false,
    /// For someone who may only look. See `quiet`.
    view_only: bool = false,
    /// The last message from the viewer (`PatchMessage.answers`), and the one
    /// that was last named in a patch.
    heard: ?u32 = null,
    answered: ?u32 = null,
    /// What the last `frame` did.
    ops: usize = 0,
    sent_tree: bool = false,
    /// Time spent so far, for profiling.
    diff_ns: u64 = 0,
    encode_ns: u64 = 0,

    pub fn init(gpa: Allocator) Sender {
        return .{ .gpa = gpa, .arenas = .{ .init(gpa), .init(gpa) }, .encoder = .init(gpa) };
    }

    pub fn deinit(self: *Sender) void {
        self.by_wire.deinit(self.gpa);
        self.by_app.deinit(self.gpa);
        self.encoder.deinit();
        for (&self.arenas) |*a| a.deinit();
    }

    /// A new connection: the other side has nothing.
    pub fn reset(self: *Sender) void {
        self.root = null;
        self.heard = null;
        self.answered = null;
        self.by_wire.clearRetainingCapacity();
        self.by_app.clearRetainingCapacity();
        self.encoder.deinit();
        self.encoder = .init(self.gpa);
    }

    pub fn appId(self: *const Sender, wire_id: u32) ?u32 {
        return if (self.by_wire.get(wire_id)) |n| n.app else null;
    }

    pub fn wireId(self: *const Sender, app_id: u32) ?u32 {
        return self.by_app.get(app_id);
    }

    /// The viewer changed a value by itself. If the app keeps it, there is
    /// nothing to send, and if not, the next frame puts it right.
    pub fn note(self: *Sender, wire_id: u32, value: []const u8) !void {
        const node = self.by_wire.get(wire_id) orelse return;
        node.own.value = try self.arenas[self.current].allocator().dupe(u8, value);
    }

    /// Append the message that brings the viewer to this frame, if it needs one.
    pub fn frame(self: *Sender, f: *const embedded.Frame, out: *std.ArrayList(u8)) !void {
        const timer: Timer = .start();
        const next = self.current +% 1;
        _ = self.arenas[next].reset(.retain_capacity);
        const a = self.arenas[next].allocator();

        var build: Build = .{ .sender = self, .a = a };
        for (f.layers.items) |layer| if (layer.owner) |owner| {
            const slot = try build.lifted.getOrPut(a, owner);
            if (!slot.found_existing) slot.value_ptr.* = .empty;
            try slot.value_ptr.append(a, layer);
        };
        const top = f.layers.items[0].root;
        const before = if (self.root) |r| if (!self.whole and compatible(top, r)) r else null else null;
        const root = try build.node(top, before);
        // References to elements without keys must use their wire IDs.
        for (build.referring.items) |n| n.extra = try remap(a, n.extra, Unkeyed{ .map = &build.wire });

        var message: std.heap.ArenaAllocator = .init(self.gpa);
        defer message.deinit();
        const m = message.allocator();
        self.ops = 0;
        self.sent_tree = false;
        var msg: ?encoding.WireMessage = null;
        if (root.old == null or self.encoder.needs_tree or self.encoder.looks.count() > MAX_LOOKS) {
            msg = .{ .tree = .{ .root = try vnode(m, root) } };
            self.sent_tree = true;
        } else {
            var ops: std.ArrayList(types.PatchOp) = .empty;
            try removals(m, root, &ops);
            try updates(m, root, &ops);
            self.ops = ops.items.len;
            if (ops.items.len > 0) msg = .{ .patch = .{ .ops = ops.items, .answers = self.answers() } };
        }
        const compared = timer.read();
        self.diff_ns += compared;
        if (msg) |it| try self.write(m, it, out);
        self.encode_ns += timer.read() - compared;

        self.current = next;
        self.root = root;
        self.by_wire.clearRetainingCapacity();
        self.by_app.clearRetainingCapacity();
        try index(self, root);
    }

    fn answers(self: *Sender) ?u32 {
        if (self.heard == self.answered) return null;
        self.answered = self.heard;
        return self.heard;
    }

    /// Tell the viewer that its last message was dealt with, if no patch has.
    pub fn answer(self: *Sender, scratch: Allocator, out: *std.ArrayList(u8)) !void {
        if (self.answers()) |seq| try self.write(scratch, .{ .patch = .{ .ops = &.{}, .answers = seq } }, out);
    }

    /// Append any message with a header of this connection.
    pub fn write(self: *Sender, scratch: Allocator, msg: encoding.WireMessage, out: *std.ArrayList(u8)) !void {
        const payload = try self.encoder.encode(scratch, msg);
        self.seq += 1;
        const header = @import("../core/wire.zig").encodeHeader(msg.messageType(), @intCast(payload.len), self.session, self.seq);
        try out.appendSlice(self.gpa, &header);
        try out.appendSlice(self.gpa, payload);
    }

    fn index(self: *Sender, node: *Node) !void {
        node.old = null;
        node.taken = false;
        try self.by_wire.put(self.gpa, node.id, node);
        try self.by_app.put(self.gpa, node.app, node.id);
        for (node.children) |child| try index(self, child);
    }
};

const Build = struct {
    sender: *Sender,
    a: Allocator,
    /// The layers that `arrange` took out of an element's children.
    lifted: std.AutoHashMapUnmanaged(*const Element, std.ArrayList(@import("../viewer/interaction.zig").Layer)) = .empty,
    /// The wire ID of elements without a key.
    wire: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    referring: std.ArrayList(*Node) = .empty,

    fn node(b: *Build, src: *const Element, old: ?*Node) Allocator.Error!*Node {
        const out = try b.a.create(Node);
        var id = src.id;
        if (id >= UNKEYED) {
            if (old) |o| id = o.id else {
                id = b.sender.next_unkeyed;
                b.sender.next_unkeyed = if (id == std.math.maxInt(u32)) UNKEYED else id + 1;
            }
            try b.wire.put(b.a, src.id, id);
        }
        out.* = .{ .id = id, .app = src.id, .kind = src.node_type, .old = old, .own = try clone(b.a, src.props), .look = &types.no_look, .extra = &types.no_extra };
        if (b.sender.view_only) try quiet(b.a, out.kind, &out.own);
        // Empty is the same as absent for these, so send one of them.
        inline for (clearable) |name| if (@field(out.own, name)) |v| {
            if (v.len == 0) @field(out.own, name) = null;
        };
        if (src.look != &types.no_look) {
            const look = try b.a.create(types.Look);
            look.* = try clone(b.a, src.look.*);
            out.look = look;
        }
        if (src.extra != &types.no_extra) {
            const extra = try b.a.create(types.Extra);
            extra.* = try clone(b.a, src.extra.*);
            out.extra = extra;
            try b.referring.append(b.a, out);
        }
        try b.children(out, src);
        return out;
    }

    /// The children as the app declared them: those in the flow, with the
    /// layers back where they were.
    fn children(b: *Build, out: *Node, src: *const Element) Allocator.Error!void {
        const flow = src.children.items;
        const layers = if (b.lifted.get(src)) |l| l.items else &.{};
        // Layout depends on the declared order, also among layered siblings.
        const declared = try b.a.alloc(?*const Element, flow.len + layers.len);
        @memset(declared, null);
        for (layers) |layer| declared[layer.at] = layer.root;
        var rest = flow;
        for (declared) |*slot| if (slot.* == null) {
            slot.* = rest[0];
            rest = rest[1..];
        };
        out.children = try b.a.alloc(*Node, declared.len);
        var matcher: Matcher = try .init(b.a, if (out.old) |o| o.children else &.{});
        for (out.children, declared) |*to, child| to.* = try b.node(child.?, matcher.match(child.?));
    }
};

/// Keyed children are found by ID. Those without a key are matched in order
/// with the others of their type under the same parent.
const Matcher = struct {
    old: []*Node,
    by_id: std.AutoHashMapUnmanaged(u32, *Node) = .empty,
    at: [std.meta.fields(types.NodeType).len]usize = @splat(0),

    fn init(a: Allocator, old: []*Node) !Matcher {
        var m: Matcher = .{ .old = old };
        if (old.len > 8) for (old) |n| if (n.app < UNKEYED) try m.by_id.put(a, n.id, n);
        return m;
    }

    fn match(m: *Matcher, src: *const Element) ?*Node {
        const found: ?*Node = if (src.id >= UNKEYED) next: {
            const at = &m.at[@intFromEnum(src.node_type)];
            while (at.* < m.old.len) {
                const n = m.old[at.*];
                at.* += 1;
                if (n.app >= UNKEYED and n.kind == src.node_type) break :next n;
            }
            break :next null;
        } else if (m.old.len > 8) m.by_id.get(src.id) else for (m.old) |n| {
            if (n.app == src.id) break n;
        } else null;
        const n = found orelse return null;
        if (n.taken or !compatible(src, n)) return null;
        n.taken = true;
        return n;
    }
};

/// Properties that are taken away by setting them empty, which means the same.
/// They come and go on fields as the user types, and sending a field again can
/// undo typing that is still on its way to the app.
pub const clearable = [_][]const u8{ "description", "states" };

fn clears(comptime name: []const u8) bool {
    for (clearable) |c| if (std.mem.eql(u8, c, name)) return true;
    return false;
}

/// Whether a patch can turn `old` into `new`. It cannot change the type, or
/// take any other property away: `set` only sets. Such an element is sent again.
fn compatible(new: *const Element, old: *const Node) bool {
    return new.node_type == old.kind and (new.id >= UNKEYED) == (old.app >= UNKEYED) and
        (new.id >= UNKEYED or new.id == old.app) and
        !unsets(types.Own, &new.props, &old.own) and !unsets(types.Look, new.look, old.look) and !unsets(types.Extra, new.extra, old.extra);
}

fn unsets(comptime T: type, new: *const T, old: *const T) bool {
    inline for (std.meta.fields(T)) |f| if (comptime !clears(f.name)) {
        if (@field(old, f.name) != null and @field(new, f.name) == null) return true;
    };
    return false;
}

/// Take away what lets a person act on an element. A field keeps its text, to
/// read and copy, and a password only its length.
pub fn quiet(a: Allocator, kind: types.NodeType, own: *types.Own) Allocator.Error!void {
    own.interactive = null;
    own.tab_index = null;
    own.action = null;
    if (kind != .input) return;
    const old = own.states orelse &.{};
    for (old) |s| {
        if (std.mem.eql(u8, s, "read-only")) break;
    } else {
        const with = try a.alloc([]const u8, old.len + 1);
        @memcpy(with[0..old.len], old);
        with[old.len] = "read-only";
        own.states = with;
    }
    const flags = own.flags orelse types.Flags{};
    if (flags.secret) if (own.value) |v| {
        const dots = try a.alloc(u8, std.unicode.utf8CountCodepoints(v) catch v.len);
        @memset(dots, '*');
        own.value = dots;
    };
}

/// Elements without keys, and their wire IDs.
const Unkeyed = struct {
    map: *const std.AutoHashMapUnmanaged(u32, u32),

    pub fn id(self: Unkeyed, v: u32) u32 {
        return if (v >= UNKEYED) self.map.get(v) orelse v else v;
    }
};

/// Replace the references to other elements by what `ids.id` says.
pub fn remap(a: Allocator, extra: *const types.Extra, ids: anytype) !*const types.Extra {
    const out = try a.create(types.Extra);
    out.* = extra.*;
    const to = @TypeOf(ids).id;
    if (out.place) |*p| if (p.anchor) |v| {
        p.anchor = to(ids, v);
    };
    if (out.source) |v| out.source = to(ids, v);
    if (out.scroll_left_with) |v| out.scroll_left_with = to(ids, v);
    if (out.scroll_top_with) |v| out.scroll_top_with = to(ids, v);
    if (out.collection) |*info| {
        info.active = to(ids, info.active);
        info.controls = to(ids, info.controls);
    }
    if (out.range) |*r| if (r.split) |*s| {
        s.track = to(ids, s.track);
    };
    if (out.rules) |rules| {
        const copy = try a.dupe(types.SizeRule, rules);
        for (copy) |*rule| switch (rule.source) {
            .units => {},
            inline .natural_of, .width_of, .height_of => |v, tag| rule.source = @unionInit(types.SizeRule.Source, @tagName(tag), to(ids, v)),
        };
        out.rules = copy;
    }
    return out;
}

/// The same value. `std.meta.eql` would compare where text is, not what it says.
pub fn eql(x: anytype, y: @TypeOf(x)) bool {
    const T = @TypeOf(x);
    switch (@typeInfo(T)) {
        .float => |f| return @as(std.meta.Int(.unsigned, f.bits), @bitCast(x)) == @as(std.meta.Int(.unsigned, f.bits), @bitCast(y)),
        .bool, .int, .@"enum" => return x == y,
        .void => return true,
        .optional => return if (x) |v| if (y) |w| eql(v, w) else false else y == null,
        .pointer => |p| {
            if (x.len != y.len) return false;
            if (p.child == u8) return std.mem.eql(u8, x, y);
            for (x, y) |v, w| if (!eql(v, w)) return false;
            return true;
        },
        .array => {
            for (x, y) |v, w| if (!eql(v, w)) return false;
            return true;
        },
        .@"struct" => |s| {
            inline for (s.fields) |f| if (!eql(@field(x, f.name), @field(y, f.name))) return false;
            return true;
        },
        .@"union" => return std.meta.activeTag(x) == std.meta.activeTag(y) and switch (x) {
            inline else => |v, tag| eql(v, @field(y, @tagName(tag))),
        },
        else => @compileError("cannot compare " ++ @typeName(T)),
    }
}

fn properties(node: *const Node) types.NodeProps {
    var out: types.NodeProps = .{};
    inline for (std.meta.fields(types.Own)) |f| @field(out, f.name) = @field(node.own, f.name);
    inline for (std.meta.fields(types.Look)) |f| @field(out, f.name) = @field(node.look, f.name);
    inline for (std.meta.fields(types.Extra)) |f| @field(out, f.name) = @field(node.extra, f.name);
    return out;
}

fn vnode(a: Allocator, node: *const Node) Allocator.Error!types.VNode {
    const kids = try a.alloc(types.VNode, node.children.len);
    for (kids, node.children) |*to, child| to.* = try vnode(a, child);
    return .{ .id = node.id, .node_type = node.kind, .props = properties(node), .children = kids };
}

/// All removals go first, so that an element that moves to another parent has
/// left before it arrives.
fn removals(a: Allocator, node: *const Node, ops: *std.ArrayList(types.PatchOp)) Allocator.Error!void {
    const old = node.old orelse return;
    var i = old.children.len;
    while (i > 0) {
        i -= 1;
        if (!old.children[i].taken) try ops.append(a, .{ .target = node.id, .children_remove = .{ .index = @intCast(i) } });
    }
    for (node.children) |child| try removals(a, child, ops);
}

fn updates(a: Allocator, node: *const Node, ops: *std.ArrayList(types.PatchOp)) Allocator.Error!void {
    const old = node.old.?;
    var set: types.NodeProps = .{};
    var changed = false;
    inline for (.{ .{ types.Own, &node.own, &old.own }, .{ types.Look, node.look, old.look }, .{ types.Extra, node.extra, old.extra } }) |part| {
        inline for (std.meta.fields(part[0])) |f| if (!eql(@field(part[1], f.name), @field(part[2], f.name))) {
            @field(set, f.name) = @field(part[1], f.name);
            if (comptime clears(f.name)) {
                if (@field(set, f.name) == null) @field(set, f.name) = &.{};
            }
            changed = true;
        };
    }
    if (changed) try ops.append(a, .{ .target = node.id, .set = set });

    // The children that are left, as the viewer has them at each step.
    var now: std.ArrayList(*const Node) = .empty;
    for (old.children) |child| if (child.taken) try now.append(a, child);
    for (node.children, 0..) |child, i| {
        if (child.old) |was| {
            if (i < now.items.len and now.items[i] == was) continue;
            var from = i + 1;
            while (now.items[from] != was) from += 1;
            try ops.append(a, .{ .target = node.id, .children_move = .{ .from = @intCast(from), .to = @intCast(i) } });
            _ = now.orderedRemove(from);
            try now.insert(a, i, was);
        } else {
            try ops.append(a, .{ .target = node.id, .children_insert = .{ .index = @intCast(i), .node = try vnode(a, child) } });
            try now.insert(a, i, child);
        }
    }
    for (node.children) |child| if (child.old != null) try updates(a, child, ops);
}

// ── The app's side of a connection ─────────────────────────────────

/// The cells that carry a viewer's input (protocol.md §6.0).
pub const cells = struct {
    pub const focus = @intFromEnum(slots.InputCell.focused_node);
    pub const pointer = @intFromEnum(slots.InputCell.pointer_position);
    pub const click = @intFromEnum(slots.InputCell.click);
    pub const key = @intFromEnum(slots.InputCell.key);
    pub const text = @intFromEnum(slots.InputCell.text_commit);
    pub const scroll = @intFromEnum(slots.InputCell.scroll_position);
    pub const modifiers = @intFromEnum(slots.InputCell.modifier_state);
    pub const scheme = @intFromEnum(slots.PreferenceCell.color_scheme);
    pub const motion = @intFromEnum(slots.PreferenceCell.reduced_motion);
    pub const main = @intFromEnum(slots.PreferenceCell.main_modifier);
    pub const zone = @intFromEnum(slots.PreferenceCell.time_zone);
    pub const offset = @intFromEnum(slots.PreferenceCell.utc_offset);
    pub const hours = @intFromEnum(slots.PreferenceCell.hour_cycle);
    pub const letters = @intFromEnum(slots.PreferenceCell.letter_widths);
    /// What a viewer reports of its user, wherever it happens.
    pub const input = [_]u32{ focus, pointer, click, key, text, scroll, modifiers };
};

const MAX_WRITES = 64;

/// No element has it, so the router finds nothing.
const NOTHING: u32 = std.math.maxInt(u32);

/// Runs a component app for a viewer: give it what arrives, and send what it
/// leaves in `out`. It has no transport and no clock of its own.
pub const Session = struct {
    gpa: Allocator,
    host: *Host,
    sender: Sender,
    decoder: encoding.Decoder = .{ .max_elements = 1024 },
    view: ui_mod.View,
    ctx: *anyopaque,
    build: *const fn (ctx: *anyopaque, ui: *ui_mod.Ui) void,
    /// Frames to send. The caller empties it.
    out: std.ArrayList(u8) = .empty,
    /// This viewer may look, scroll and choose its colors, and nothing else.
    /// What it sends besides is dropped here, whatever it shows. Set it before
    /// `start`. Everything that is built is sent, so the app must leave out
    /// what this person may not see.
    view_only: bool = false,
    buttons: u32 = 0,
    modifiers: u32 = 0,
    /// The pictures that the viewer has, and which version of each.
    pictures: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// The viewer was asked how its user reads times.
    clocked: bool = false,
    zone: [64]u8 = undefined,
    /// How wide the viewer's letters are, for `view.stack`.
    widths: Widths = undefined,
    stack: @import("../viewer/text_stack.zig").TextStack = undefined,
    /// Time spent building frames, for profiling.
    build_ns: u64 = 0,

    pub fn init(gpa: Allocator, host: *Host, view: ui_mod.View, ctx: *anyopaque, build: *const fn (*anyopaque, *ui_mod.Ui) void) Session {
        var wider = view;
        wider.ahead = @max(view.ahead, AHEAD);
        return .{ .gpa = gpa, .host = host, .view = wider, .ctx = ctx, .build = build, .sender = .init(gpa) };
    }

    pub fn deinit(self: *Session) void {
        self.sender.deinit();
        self.pictures.deinit(self.gpa);
        self.out.deinit(self.gpa);
    }

    /// Say what a new viewer needs to know, and show it the first tree.
    pub fn start(self: *Session) !void {
        self.sender.reset();
        self.sender.view_only = self.view_only;
        self.buttons = 0;
        self.pictures.clearRetainingCapacity();
        self.clocked = false;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // Every look of the standard controls, so that a viewer needs to know
        // nothing about them.
        for (try (controls.Controls{ .arena = a }).styles()) |d| try self.sender.write(a, .{ .define = .{ .slot = d.slot, .value = d.value } }, &self.out);
        var subs: [11]types.CellSubscription = undefined;
        const wanted = cells.input ++ [_]u32{ cells.scheme, cells.motion, cells.main, cells.letters };
        for (&subs, wanted) |*s, slot| s.* = .{ .slot = slot };
        try self.sender.write(a, .{ .subscribe = .{ .subscriptions = &subs } }, &self.out);
        try self.step(.none, null);
    }

    /// Build a frame after an event, and write what changed.
    pub fn step(self: *Session, event: ui_mod.Event, clicks: ?u32) !void {
        const timer: Timer = .start();
        try self.host.begin(self.view, event);
        if (clicks) |n| self.host.clicks = n;
        while (try self.host.next()) |ui| self.build(self.ctx, ui);
        const f = try self.host.finish();
        self.build_ns += timer.read();
        try self.supply();
        try self.sender.frame(f, &self.out);
    }

    /// Send what elements refer to before them.
    pub fn supply(self: *Session) !void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const all = &self.host.viewer.pictures.map;
        for (all.values()) |p| if (p.id < @import("../viewer/pictures.zig").Pictures.LETTERS) {
            const known = try self.pictures.getOrPut(self.gpa, p.id);
            if (known.found_existing and known.value_ptr.* == p.revision) continue;
            known.value_ptr.* = p.revision;
            try self.sender.write(a, .{ .picture = .{ .slot = p.id, .width = p.width, .height = p.height, .pixels = p.pixels[0 .. @as(usize, p.width) * p.height * 4] } }, &self.out);
        };
        var gone: std.ArrayList(u32) = .empty;
        var it = self.pictures.keyIterator();
        while (it.next()) |id| if (!all.contains(id.*)) try gone.append(a, id.*);
        for (gone.items) |id| {
            _ = self.pictures.remove(id);
            try self.sender.write(a, .{ .picture = .{ .slot = id, .width = 0, .height = 0 } }, &self.out);
        }
        if (self.host.clocked and !self.clocked) {
            self.clocked = true;
            try self.sender.write(a, .{ .subscribe = .{ .subscriptions = &.{ .{ .slot = cells.zone }, .{ .slot = cells.offset }, .{ .slot = cells.hours } } } }, &self.out);
        }
    }

    /// Take a message from the viewer. Anything it may not send is an error.
    pub fn receive(self: *Session, header: types.FrameHeader, payload: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        switch (header.msg_type) {
            .env, .update, .error_msg => {},
            else => return error.Unexpected,
        }
        const message = try self.decoder.decode(arena.allocator(), header.msg_type, payload);
        if (header.msg_type != .error_msg) self.sender.heard = @truncate(header.seq);
        try self.handle(arena.allocator(), message);
    }

    /// The rest of `receive`, for a proxy, which decides by itself which
    /// messages are answered.
    pub fn handle(self: *Session, scratch: Allocator, message: encoding.WireMessage) !void {
        switch (message) {
            .env => |m| {
                const env = m.env_info;
                if (env.display_width > 1 << 16 or env.display_height > 1 << 16) return error.BadValue;
                self.view.width = @floatFromInt(env.display_width);
                self.view.height = @floatFromInt(env.display_height);
                try self.step(.none, null);
                try self.sender.answer(scratch, &self.out);
            },
            // One user event writes a few cells. Each may rebuild the frame.
            .update => |m| {
                if (m.updates.len > MAX_WRITES) return error.TooLarge;
                try self.apply(m.updates);
                // The viewer has moved already, and must hear if the app has not.
                for (m.updates) |u| if (u.slot == cells.scroll) {
                    try self.sender.answer(scratch, &self.out);
                    break;
                };
            },
            .error_msg => |e| std.log.warn("viewer: {s}: {s}", .{ e.code, e.message }),
            else => return error.Unexpected,
        }
    }

    fn apply(self: *Session, list: []const types.CellUpdateWire) !void {
        var pointer = false;
        var key = false;
        var text = false;
        var click = false;
        var clicks: ?u32 = null;
        for (list) |u| {
            if (u.value != .raw) return error.BadValue;
            const v = u.value.raw;
            switch (u.slot) {
                cells.pointer => pointer = true,
                cells.key => key = true,
                cells.text => text = true,
                cells.click => {
                    click = true;
                    clicks = whole(v, "clickCount");
                },
                cells.modifiers => self.modifiers = whole(v, "modifiers") orelse 0,
                else => {},
            }
        }
        for (list, 1..) |u, next| {
            const v = u.value.raw;
            if (self.view_only) switch (u.slot) {
                cells.pointer, cells.scroll, cells.scheme, cells.motion, cells.main, cells.zone, cells.offset, cells.hours, cells.letters => {},
                else => continue,
            };
            switch (u.slot) {
                cells.pointer => try self.pointed(v, clicks),
                // A click by itself comes from assistive technology or an
                // agent. Otherwise it only says how often the pointer was.
                cells.click => if (!pointer and !key) {
                    const target = self.targetOf(v) orelse continue;
                    try self.input(.{ .kind = .click, .target = target, .click_count = clicks orelse 1 }, null);
                },
                cells.key => if (!text) try self.keyed(v),
                cells.text => {
                    const wire_id = whole(v, "target") orelse continue;
                    const value = string(v, "text") orelse return error.BadValue;
                    const app = self.sender.appId(wire_id) orelse continue;
                    try self.sender.note(wire_id, value);
                    const source = std.meta.stringToEnum(types.TextSource, string(v, "source") orelse "") orelse .keyboard;
                    try self.input(.{ .kind = .value_change, .target = app, .value = value, .source = source }, null);
                },
                cells.focus => if (!pointer and !key and !click) {
                    const target = self.targetOf(v);
                    try self.input(.{ .kind = if (target != null) .focus else .blur, .target = target }, null);
                },
                cells.scroll => {
                    // Only the last place asked for counts.
                    const later = for (list[next..]) |x| {
                        if (x.slot == cells.scroll and whole(x.value.raw, "target") == whole(v, "target")) break true;
                    } else false;
                    if (!later) try self.scrolled(v);
                },
                // The app may show something else, so build again.
                cells.scheme => if (string(v, "value")) |s| {
                    try self.host.viewer.setDark(std.mem.eql(u8, s, "dark"));
                    try self.step(.none, null);
                },
                cells.motion => if (string(v, "value")) |s| {
                    self.view.still = std.mem.eql(u8, s, "reduce");
                    try self.step(.none, null);
                },
                cells.main => if (string(v, "value")) |s| {
                    self.view.main = if (std.mem.eql(u8, s, "command")) .command else .control;
                    try self.step(.none, null);
                },
                cells.letters => if (string(v, "value")) |s| {
                    self.widths = if (s.len > 0) try .read(s) else undefined;
                    self.stack = self.widths.asTextStack();
                    self.view.stack = if (s.len > 0) &self.stack else null;
                    try self.step(.none, null);
                },
                cells.zone => if (string(v, "value")) |s| {
                    if (s.len > self.zone.len) return error.BadValue;
                    @memcpy(self.zone[0..s.len], s);
                    self.view.clock.zone = self.zone[0..s.len];
                    try self.step(.none, null);
                },
                cells.offset => {
                    const minutes = number(v, "value") orelse return error.BadValue;
                    if (@abs(minutes) > 24 * 60) return error.BadValue;
                    self.view.clock.offset = @intFromFloat(minutes);
                    try self.step(.none, null);
                },
                cells.hours => {
                    self.view.clock.twelve = number(v, "value") == 12;
                    try self.step(.none, null);
                },
                else => {},
            }
        }
    }

    fn input(self: *Session, event: types.InputEvent, clicks: ?u32) !void {
        try self.step(.{ .input = .{ .input = event } }, clicks);
    }

    fn targetOf(self: *const Session, v: RawObject) ?u32 {
        return self.sender.appId(whole(v, "target") orelse return null);
    }

    fn pointed(self: *Session, v: RawObject, clicks: ?u32) !void {
        const x = number(v, "x") orelse return error.BadValue;
        const y = number(v, "y") orelse return error.BadValue;
        const buttons = if (self.view_only) 0 else whole(v, "buttons") orelse 0;
        const was = self.buttons;
        self.buttons = buttons;
        var event: types.InputEvent = .{ .kind = .pointer_move, .x = x, .y = y, .buttons = buttons, .modifiers = self.modifiers };
        if (buttons & 1 != 0 and was & 1 == 0) event.kind = .pointer_down else if (buttons & 1 == 0 and was & 1 != 0) event.kind = .pointer_up;
        // What counts is what the user saw there. If the app has moved on since
        // that was drawn, or measures text in another way, it may be elsewhere
        // now. If it is gone, this is for nothing.
        const f = if (self.host.frame) |*f| f else return;
        const here = if (f.router(0).hit(x, y)) |n| self.sender.wireId(n.id) else null;
        if (here != whole(v, "target")) event.target = self.targetOf(v) orelse NOTHING;
        try self.input(event, clicks);
    }

    fn keyed(self: *Session, v: RawObject) !void {
        const name = string(v, "key") orelse return error.BadValue;
        const phase = std.meta.stringToEnum(types.KeyPhase, string(v, "phase") orelse "") orelse .press;
        // The viewer does the editing, and where its caret is stays there. A
        // key that only edits, and changed nothing there, must not edit here.
        if (self.host.viewer.core.editor != null) {
            const control = self.modifiers & (types.Modifiers.control | types.Modifiers.meta) != 0;
            const edits = [_][]const u8{ "Backspace", "Delete" };
            for (edits) |e| if (std.ascii.eqlIgnoreCase(name, e)) return;
            if (control and (std.ascii.eqlIgnoreCase(name, "z") or std.ascii.eqlIgnoreCase(name, "y"))) return;
        }
        try self.input(.{ .kind = .key, .key_name = name, .phase = phase, .modifiers = self.modifiers }, null);
    }

    /// The viewer says where the user wants an area to be. The components
    /// think in how far to move it.
    fn scrolled(self: *Session, v: RawObject) !void {
        const id = self.targetOf(v) orelse return;
        const f = if (self.host.frame) |*f| f else return;
        const node = f.tree.node_index.get(id) orelse return;
        const at = offsets(node);
        const left = number(v, "scrollLeft") orelse return error.BadValue;
        const top = number(v, "scrollTop") orelse return error.BadValue;
        self.host.reach.id = id;
        for (&self.host.reach.ahead, [_][]const u8{ "aheadLeft", "aheadTop" }, [_]f32{ self.view.width, self.view.height }) |*ahead, name, size| {
            const by = std.math.clamp(number(v, name) orelse 0, -MAX_AHEAD * size, MAX_AHEAD * size);
            ahead.* = .{ @max(0, -by), @max(0, by) };
        }
        try self.step(.{ .scroll = .{ left - at[0], top - at[1] } }, null);
    }
};

/// Where a scroll area is, x then y, in all of what it could show.
pub fn offsets(node: *const Element) [2]f32 {
    const e = node.extra.extent orelse types.Extent{};
    return .{ e.x + (node.props.scroll_left orelse 0), e.y + (node.props.scroll_top orelse 0) };
}

pub fn number(v: RawObject, name: []const u8) ?f32 {
    const found = v.get(name) orelse return null;
    if (found != .number or !std.math.isFinite(found.number) or @abs(found.number) > 1e9) return null;
    return @floatCast(found.number);
}

pub fn whole(v: RawObject, name: []const u8) ?u32 {
    const found = v.get(name) orelse return null;
    if (found != .number or !(found.number >= 0 and found.number <= std.math.maxInt(u32))) return null;
    return @intFromFloat(found.number);
}

pub fn string(v: RawObject, name: []const u8) ?[]const u8 {
    const found = v.get(name) orelse return null;
    return if (found == .string) found.string else null;
}
