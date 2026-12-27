//! Shows apps that run elsewhere inside another app (specs/remote.md).
//!
//! A `Source` is the connection to one app. To that app it looks like a viewer.
//! A `Proxy` is the connection to one viewer, which sees one app. In between is
//! an ordinary component app, the shell, that calls `Proxy.mount` where another
//! app belongs. So splits, tabs and title bars are the usual components.
//!
//! Several sources can be in one proxy, and several proxies can show the same
//! source. Then one of them drives it, and the others look on.
//!
//! Like `Session` and `Screen` this has no transport and no clock: give it what
//! arrives, and send what is left in `out`. After giving a source something,
//! call `refresh` on every proxy.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Widths = @import("../viewer/widths.zig").Widths;
const TextStack = @import("../viewer/text_stack.zig").TextStack;
const types = @import("../core/types.zig");
const encoding = @import("../core/encoding.zig");
const slots = @import("../core/slots.zig");
const expr = @import("../core/expr.zig");
const core_mod = @import("../viewer/viewer_core.zig");
const Mirror = @import("../viewer/mirror.zig").Mirror;
const Outbox = @import("../viewer/outbox.zig").Outbox;
const Pictures = @import("../viewer/pictures.zig").Pictures;
const limits = @import("../viewer/remote.zig").limits;
const reached = @import("../viewer/remote.zig").Screen.reached;
const ui_mod = @import("ui.zig");
const remote = @import("remote.zig");
const Ui = ui_mod.Ui;
const Host = ui_mod.Host;
const Node = types.RenderNode;
const Rect = types.ComputedLayout;
const cells = remote.cells;

/// What one app may use of a viewer that others are in too.
const MAX_NODES = 40_000;
const MAX_SLOTS = 2048;
/// Room for the shell around it.
const MAX_DEPTH = encoding.max_tree_depth - 32;
/// Unanswered messages, before a source counts as not answering.
const MAX_WAITING = 1024;

/// No element and no slot has this number.
const NOTHING = std.math.maxInt(u32);

pub const Source = struct {
    gpa: Allocator,
    /// Never used again, unlike its address.
    id: u64,
    mirror: Mirror,
    /// Checks what the app defines, and delivers what it subscribed to.
    core: core_mod.ViewerCore,
    outbox: Outbox,
    /// What its elements show, by its own numbers.
    pictures: Pictures,
    /// The last zone it was told.
    zone: std.ArrayList(u8) = .empty,
    /// The widths of letters that it was told, and what they were made from.
    letters: [Widths.LONGEST]u8 = undefined,
    measured: [4]f32 = @splat(0),
    /// Frames to send to the app. The caller empties it.
    out: std.ArrayList(u8) = .empty,
    /// The slots that the app defined, the latest last, and when.
    defined: std.AutoArrayHashMapUnmanaged(u32, u64) = .empty,
    defines: u64 = 0,
    /// Goes up when there is something new to show.
    revision: u64 = 1,
    /// The last message that the app has answered, if it does that at all.
    answered: ?u32 = null,
    /// The connection ended. What it last showed stays, but does nothing.
    lost: bool = false,
    /// Whose size, input and preferences it has.
    driver: ?*Proxy = null,
    width: u32 = 0,
    height: u32 = 0,

    var count: std.atomic.Value(u64) = .init(1);

    pub fn init(gpa: Allocator) !Source {
        var mirror: Mirror = .init(gpa);
        mirror.max_depth = MAX_DEPTH;
        mirror.max_nodes = MAX_NODES;
        mirror.decoder.max_elements = MAX_NODES;
        return .{ .gpa = gpa, .id = count.fetchAdd(1, .monotonic), .mirror = mirror, .core = try .init(gpa, drop, null), .outbox = .init(gpa), .pictures = .{ .allocator = gpa } };
    }

    fn drop(_: ?*anyopaque, _: core_mod.OutMessage) void {}

    /// Call `Proxy.forget` first, on each proxy that showed it.
    pub fn deinit(self: *Source) void {
        self.mirror.deinit();
        self.core.deinit();
        self.outbox.deinit();
        self.pictures.deinit();
        self.zone.deinit(self.gpa);
        self.out.deinit(self.gpa);
        self.defined.deinit(self.gpa);
    }

    /// Take a message from the app. After an error the connection is of no more
    /// use, and the source is lost.
    pub fn receive(self: *Source, header: types.FrameHeader, payload: []const u8) !void {
        if (self.lost) return error.Lost;
        errdefer self.close();
        switch (header.msg_type) {
            .tree, .patch, .define, .subscribe, .schema, .data, .error_msg, .picture => {},
            else => return error.Unexpected,
        }
        var message: std.heap.ArenaAllocator = .init(self.gpa);
        defer message.deinit();
        self.outbox.bind(&self.core);
        switch (try self.mirror.receive(message.allocator(), header.msg_type, payload)) {
            .tree => self.revision += 1,
            .patch => |m| {
                if (m.answers) |seq| self.answered = seq;
                if (m.ops.len > 0) self.revision += 1;
            },
            .define => |m| {
                if (!self.defined.contains(m.slot) and self.defined.count() >= MAX_SLOTS) return error.TooLarge;
                if (try self.core.handleDefine(m.slot, m.value)) {
                    _ = self.defined.orderedRemove(m.slot);
                    self.defines += 1;
                    try self.defined.put(self.gpa, m.slot, self.defines);
                    self.revision += 1;
                }
            },
            .picture => |m| {
                try self.pictures.receive(m);
                self.revision += 1;
            },
            .subscribe => |m| {
                if (m.subscriptions.len > 64) return error.TooLarge;
                var subs: [64]core_mod.Subscription = undefined;
                for (m.subscriptions, subs[0..m.subscriptions.len]) |s, *to| to.* = .{
                    .slot = s.slot,
                    .max_rate_hz = if (s.max_rate_hz) |hz| (if (hz > 0) hz else null) else null,
                    .debounce_ms = s.debounce_ms,
                    .coalesce = if (s.coalesce == .latest) .latest else .batch,
                };
                self.outbox.listening = true;
                defer self.outbox.listening = false;
                try self.core.handleSubscribe(subs[0..m.subscriptions.len], m.unsubscribe);
            },
            else => {},
        }
        // Errors, and the preferences it asked for.
        _ = try self.outbox.flush(&self.out);
    }

    /// The app has gone.
    pub fn close(self: *Source) void {
        self.lost = true;
        self.revision += 1;
    }

    fn write(self: *Source, slot: u32, fields: []const expr.RawField, now: ?f64) !void {
        self.outbox.bind(&self.core);
        self.outbox.listening = true;
        defer self.outbox.listening = false;
        try self.core.writeCell(slot, fields, milliseconds(now));
    }

    fn flush(self: *Source, now: ?f64) !void {
        self.outbox.bind(&self.core);
        self.outbox.listening = true;
        defer self.outbox.listening = false;
        // Without a clock nothing can wait.
        if (now != null) try self.core.tick(milliseconds(now)) else self.core.flushPending();
        _ = try self.outbox.flush(&self.out);
    }

    fn focus(self: *Source, id: ?u32, now: ?f64) !void {
        try self.write(cells.focus, &.{.{ .key = "target", .value = if (id) |v| .{ .number = @floatFromInt(v) } else .null_val }}, now);
        try self.flush(now);
    }

    fn resize(self: *Source, width: u32, height: u32) !void {
        self.width = width;
        self.height = height;
        self.revision += 1;
        try self.outbox.send(.{ .env = .{ .env_info = .{ .size_unit = .px, .display_width = width, .display_height = height, .text_metrics = if (self.measured[0] == 0) .canonical else .platform } } }, &self.out);
    }

    /// How this viewer measures text, if the app has not heard of it.
    fn measure(self: *Source, stack: ?*const TextStack, now: ?f64) !void {
        const sign = Widths.sign(stack);
        if (std.mem.eql(f32, &sign, &self.measured)) return;
        self.measured = sign;
        // The old value is in the same place.
        try self.core.preferences.put(cells.letters, .{ .string = "" });
        if (stack) |s| try self.prefer(cells.letters, .{ .string = Widths.of(s).write(&self.letters) }, now) else {
            self.outbox.bind(&self.core);
            self.outbox.listening = true;
            defer self.outbox.listening = false;
            try self.core.setPreference(cells.letters, .{ .string = "" }, milliseconds(now));
        }
    }

    /// `value` has to last.
    fn prefer(self: *Source, slot: u32, value: core_mod.PrefValue, now: ?f64) !void {
        if (self.core.preferences.get(slot)) |old| if (std.meta.activeTag(old) == value) switch (value) {
            .string => |v| if (std.mem.eql(u8, old.string, v)) return,
            .number => |v| if (old.number == v) return,
            .boolean => |v| if (old.boolean == v) return,
        };
        self.outbox.bind(&self.core);
        self.outbox.listening = true;
        defer self.outbox.listening = false;
        try self.core.setPreference(slot, value, milliseconds(now));
    }
};

fn milliseconds(now: ?f64) i64 {
    return @intFromFloat(@min(now orelse 0, 1e15));
}

pub const Mount = struct {
    /// Another viewer has it, or this one may only look.
    watch: bool = false,
    /// Called for each element before it is shown, outermost first, with the
    /// app's own IDs. It may change it. False leaves it out, with everything in
    /// it, and what is left out is never sent to this viewer.
    filter: ?struct { ctx: *anyopaque, call: *const fn (ctx: *anyopaque, node: *Node) bool } = null,
};

pub const Proxy = struct {
    gpa: Allocator,
    host: *Host,
    /// The connection to the viewer. Send what is in `session.out`, and set
    /// `session.view.time` before anything else, if there is a clock. Not there
    /// after `attach`.
    session: remote.Session,
    /// The viewer is `host` itself. This has what it reports.
    local: ?Outbox = null,
    ctx: *anyopaque,
    build: *const fn (ctx: *anyopaque, ui: *Ui) void,
    /// Where sources are in the frame that was built last.
    mounts: std.ArrayList(Mounted) = .empty,
    owners: std.AutoHashMapUnmanaged(u32, Owner) = .empty,
    /// Sources that this viewer knows the slots of.
    known: std.ArrayList(struct { source: *Source, defines: u64 = 0, slots: std.AutoHashMapUnmanaged(u32, u32) = .empty, pictures: std.AutoHashMapUnmanaged(u32, Shown) = .empty }) = .empty,
    next_slot: u32 = FIRST_SLOT,
    free_slots: std.ArrayList(u32) = .empty,
    /// The viewer's messages that sources have not answered, oldest first.
    waiting: std.ArrayList(struct { viewer: u32, source: *Source, seq: u32 }) = .empty,
    last: ?u32 = null,
    /// What has the focus, the pointer over it and the pointer held on it.
    focused: ?*Source = null,
    over: ?*Source = null,
    held: ?*Source = null,
    pressed: bool = false,
    /// It gets the keys while nothing has the focus.
    active: ?*Source = null,
    modifiers: u32 = 0,
    /// Waits for the shell to say whether it wants the key.
    key: ?struct { source: *Source, update: types.CellUpdateWire } = null,

    /// The numbers below are for the shell.
    const FIRST_SLOT = 0x10000;

    const Mounted = struct { source: ?*Source, node: u32, drives: bool, revision: u64, rect: Rect = .{} };
    const Owner = struct { mount: u32, id: u32 };
    /// The viewer's number for a picture, and the version that it has.
    const Shown = struct { slot: u32, revision: u32 = 0 };

    /// `build` is the shell. It gets this proxy only through its own `ctx`.
    pub fn create(gpa: Allocator, view: ui_mod.View, ctx: *anyopaque, build: *const fn (*anyopaque, *Ui) void) !*Proxy {
        const self = try gpa.create(Proxy);
        errdefer gpa.destroy(self);
        const host = try gpa.create(Host);
        errdefer gpa.destroy(host);
        host.* = try .init(gpa);
        self.* = .{ .gpa = gpa, .host = host, .session = .init(gpa, host, view, self, shell), .ctx = ctx, .build = build };
        return self;
    }

    /// For an app with a window of its own that shows other apps in it. `host`
    /// is its, and has to stay where it is. In each turn:
    ///
    ///     proxy.listen();
    ///     try host.begin(view, event);
    ///     try proxy.heard();
    ///     while (try host.next()) |ui| { proxy.again(); ... }
    ///     try host.finish();
    ///     try proxy.settle();   // then send what is in `out` of each source
    pub fn attach(gpa: Allocator, host: *Host) !*Proxy {
        const self = try gpa.create(Proxy);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .host = host, .session = undefined, .local = .init(gpa), .ctx = undefined, .build = undefined };
        self.local.?.bind(&host.viewer.core);
        var subs: [cells.input.len]core_mod.Subscription = undefined;
        for (&subs, cells.input) |*to, slot| to.* = .{ .slot = slot };
        try host.viewer.core.handleSubscribe(&subs, &.{});
        return self;
    }

    pub fn listen(self: *Proxy) void {
        self.local.?.listening = true;
    }

    /// What the user did goes to the sources that it was for.
    pub fn heard(self: *Proxy) !void {
        const box = &self.local.?;
        box.listening = false;
        defer box.drop();
        if (box.failed) |err| return err;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        _ = try self.route(arena.allocator(), box.writes.items, 0);
        try self.wheel();
    }

    pub fn again(self: *Proxy) void {
        self.mounts.clearRetainingCapacity();
        self.owners.clearRetainingCapacity();
    }

    pub fn settle(self: *Proxy) !void {
        if (self.key) |k| {
            self.key = null;
            if (!self.host.taken) try self.forward(k.source, k.update, &.{});
        }
        try self.sync(null);
        // Something that an app wanted to hear later.
        if (self.host.view.time) |now| if (self.wait()) |ms| {
            self.host.due = @min(self.host.due orelse std.math.inf(f64), now + ms);
        };
    }

    /// The innermost areas scroll first. What they do not use is for those
    /// around them, and in the end for the shell.
    fn wheel(self: *Proxy) !void {
        const in = &self.host.ui.input;
        if (in.scroll[0] == 0 and in.scroll[1] == 0) return;
        const f = if (self.host.frame) |*f| f else return;
        var i = in.under.len;
        while (i > 0) {
            i -= 1;
            const node = f.tree.node_index.get(in.under[i]) orelse continue;
            if (node.node_type != .scroll) continue;
            const to = self.owner(node.id) orelse return;
            const own = to.source.mirror.tree.node_index.get(to.id) orelse continue;
            const most = limits(node);
            var at = remote.offsets(own);
            const before = at;
            for (&at, &in.scroll, most) |*x, *by, end| {
                const there = std.math.clamp(x.* + by.*, 0, end);
                if (there != x.*) by.* = 0;
                x.* = there;
            }
            if (at[0] == before[0] and at[1] == before[1]) continue;
            const origin = own.extra.extent orelse types.Extent{};
            own.props.scroll_left = at[0] - origin.x;
            own.props.scroll_top = at[1] - origin.y;
            to.source.revision += 1;
            try to.source.write(cells.scroll, &.{
                .{ .key = "target", .value = .{ .number = @floatFromInt(to.id) } },
                .{ .key = "scrollTop", .value = .{ .number = at[1] } },
                .{ .key = "scrollLeft", .value = .{ .number = at[0] } },
            }, self.seen().time);
        }
    }

    fn seen(self: *const Proxy) *const ui_mod.View {
        return if (self.local != null) &self.host.view else &self.session.view;
    }

    /// Say something to the viewer.
    fn tell(self: *Proxy, a: Allocator, message: encoding.WireMessage) !void {
        if (self.local == null) return self.session.sender.write(a, message, &self.session.out);
        switch (message) {
            .define => |m| _ = try self.host.viewer.core.handleDefine(m.slot, m.value),
            .picture => |m| if (m.width == 0) self.host.viewer.pictures.remove(m.slot) else try self.host.viewer.pictures.set(m.slot, m.width, m.height, m.pixels),
            else => unreachable,
        }
    }

    pub fn destroy(self: *Proxy) void {
        while (self.known.items.len > 0) self.drop(0);
        if (self.local) |*box| {
            box.deinit();
            self.host.viewer.core.emit_ctx = null;
            self.host.viewer.core.emit_fn = Source.drop;
        } else {
            self.session.deinit();
            self.host.deinit();
            self.gpa.destroy(self.host);
        }
        self.mounts.deinit(self.gpa);
        self.owners.deinit(self.gpa);
        self.known.deinit(self.gpa);
        self.free_slots.deinit(self.gpa);
        self.waiting.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn shell(ctx: *anyopaque, ui: *Ui) void {
        const self: *Proxy = @ptrCast(@alignCast(ctx));
        // This may run more than once for a frame.
        self.again();
        self.build(self.ctx, ui);
    }

    /// Begin with a new viewer.
    pub fn start(self: *Proxy) !void {
        for (self.known.items) |*k| {
            k.defines = 0;
            k.slots.clearRetainingCapacity();
            k.pictures.clearRetainingCapacity();
        }
        self.free_slots.clearRetainingCapacity();
        self.next_slot = FIRST_SLOT;
        self.waiting.clearRetainingCapacity();
        self.last = null;
        self.pressed = false;
        self.held = null;
        try self.session.start();
        try self.sync(null);
    }

    // ── For the shell ──────────────────────────────────────────────

    /// Show an app here. It gets the size of the element that this returns,
    /// which fills what the parent has to spare unless you change its look.
    /// What opens in the app stays inside it. A viewer that only looks on
    /// scrolls if it has less room than the app was built for.
    pub fn mount(self: *Proxy, ui: *Ui, key: anytype, source: *Source, o: Mount) *Node {
        const box = ui.begin(key, .box, .{ .direction = .column, .@"align" = .stretch, .flex = 1, .layer = 1, .flags = .{ .window = true }, .role = .group });
        var drives = !o.watch and !source.lost and !self.viewOnly() and (source.driver == null or source.driver == self);
        for (self.mounts.items) |m| if (m.source == source) {
            drives = false;
        };
        const at = self.know(source) catch |err| {
            ui.fail(err);
            ui.end();
            return box;
        };
        if (drives) source.driver = self;
        const index: u32 = @intCast(self.mounts.items.len);
        self.mounts.append(self.gpa, .{ .source = source, .node = box.id, .drives = drives, .revision = source.revision }) catch |err| ui.fail(err);
        // Where the app was built for another size, that size counts.
        const inner = if (drives) null else @import("widgets.zig").area(ui, "all of it", 0);
        self.define(ui.arena, at) catch |err| ui.fail(err);
        var graft: Graft = .{ .proxy = self, .ui = ui, .known = at, .mount = index, .drives = drives, .o = o };
        const top = if (source.mirror.tree.root) |root| graft.tree(root) catch |err| none: {
            ui.fail(err);
            break :none null;
        } else null;
        if (inner) |a| a.end();
        ui.end();
        const root = top orelse return box;
        const parent = if (inner) |a| a.content else box;
        parent.children.append(ui.arena, root) catch |err| ui.fail(err);
        const extra = ui.extra(root);
        extra.layer = null;
        if (drives) extra.place = .{ .side = .over, .@"align" = .fill, .align_y = .fill } else {
            extra.place = null;
            const look = ui.look(root);
            look.width = .{ .number = @floatFromInt(source.width) };
            look.height = .{ .number = @floatFromInt(source.height) };
        }
        return box;
    }

    fn viewOnly(self: *const Proxy) bool {
        return self.local == null and self.session.view_only;
    }

    /// Whether this viewer has the source, and not another one.
    pub fn has(self: *const Proxy, source: *const Source) bool {
        return source.driver == self;
    }

    /// Take the source over from the viewer that has it. That one looks on
    /// from its next `refresh`.
    pub fn take(self: *Proxy, source: *Source) void {
        if (source.driver == self or self.viewOnly()) return;
        source.driver = self;
        source.revision += 1;
    }

    /// Before a source goes away for good. The shell must not mount it again.
    pub fn forget(self: *Proxy, source: *Source) !void {
        for (self.known.items, 0..) |*k, i| if (k.source == source) {
            // What others define there later must not meet what is left here.
            var it = k.slots.iterator();
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            while (it.next()) |e| if (e.value_ptr.* >= FIRST_SLOT) {
                try self.tell(arena.allocator(), .{ .define = .{ .slot = e.value_ptr.*, .value = .{ .cell = .{ .number = 0 } } } });
                try self.free_slots.append(self.gpa, e.value_ptr.*);
            };
            var shown = k.pictures.valueIterator();
            while (shown.next()) |p| {
                if (p.revision > 0) try self.tell(arena.allocator(), .{ .picture = .{ .slot = p.slot, .width = 0, .height = 0 } });
                try self.free_slots.append(self.gpa, p.slot);
            }
            self.drop(i);
            break;
        };
    }

    /// Without a word to the viewer.
    fn drop(self: *Proxy, at: usize) void {
        const source = self.known.items[at].source;
        self.known.items[at].slots.deinit(self.gpa);
        self.known.items[at].pictures.deinit(self.gpa);
        _ = self.known.orderedRemove(at);
        if (source.driver == self) source.driver = null;
        for (self.mounts.items, 0..) |*m, i| if (m.source == source) {
            m.source = null;
            m.drives = false;
            var gone = self.owners.iterator();
            while (gone.next()) |e| if (e.value_ptr.mount == i) {
                e.value_ptr.id = NOTHING;
            };
        };
        inline for (.{ "focused", "over", "held", "active" }) |name| if (@field(self, name) == source) {
            @field(self, name) = null;
        };
        if (self.key) |k| if (k.source == source) {
            self.key = null;
        };
        var i = self.waiting.items.len;
        while (i > 0) {
            i -= 1;
            if (self.waiting.items[i].source == source) _ = self.waiting.orderedRemove(i);
        }
    }

    // ── Slots ──────────────────────────────────────────────────────

    fn know(self: *Proxy, source: *Source) !usize {
        for (self.known.items, 0..) |k, i| if (k.source == source) return i;
        try self.known.append(self.gpa, .{ .source = source });
        return self.known.items.len - 1;
    }

    /// The viewer's number for a slot of a source.
    fn slotOf(self: *Proxy, at: usize, slot: u32) Allocator.Error!u32 {
        if (slot < slots.APP_SLOT_MIN) return slot;
        const k = &self.known.items[at];
        if (k.slots.get(slot)) |found| return found;
        // Also those that it names and never defines.
        if (k.slots.count() >= 2 * MAX_SLOTS) return NOTHING;
        const mine = if (self.shares(k.source, slot)) slot else try self.freshSlot();
        try k.slots.put(self.gpa, slot, mine);
        return mine;
    }

    /// The same for a picture. Those have numbers of their own.
    fn pictureOf(self: *Proxy, at: usize, slot: u32) Allocator.Error!u32 {
        const k = &self.known.items[at];
        if (k.pictures.get(slot)) |found| return found.slot;
        if (k.pictures.count() >= 2 * MAX_SLOTS) return NOTHING;
        const mine = try self.freshSlot();
        try k.pictures.put(self.gpa, slot, .{ .slot = mine });
        return mine;
    }

    fn freshSlot(self: *Proxy) !u32 {
        if (self.free_slots.pop()) |slot| return slot;
        self.next_slot += 1;
        return self.next_slot - 1;
    }

    /// Most apps define the same looks for the standard controls, and the
    /// viewer has those from the shell.
    fn shares(self: *const Proxy, source: *const Source, slot: u32) bool {
        const theirs = source.core.slots.get(slot) orelse return false;
        const ours = self.host.viewer.core.slots.get(slot) orelse return false;
        return theirs.* == .cell and ours.* == .cell and !refersToApp(theirs.cell) and remote.eql(theirs.cell, ours.cell);
    }

    /// Tell the viewer what the source has defined since the last time.
    fn define(self: *Proxy, a: Allocator, at: usize) !void {
        const k = &self.known.items[at];
        const source = k.source;
        for (source.pictures.map.values()) |p| {
            const mine = try self.pictureOf(at, p.id);
            if (mine == NOTHING) continue;
            const shown = k.pictures.getPtr(p.id).?;
            if (shown.revision == p.revision) continue;
            shown.revision = p.revision;
            try self.tell(a, .{ .picture = .{ .slot = mine, .width = p.width, .height = p.height, .pixels = p.pixels[0 .. @as(usize, p.width) * p.height * 4] } });
        }
        var shown = k.pictures.iterator();
        while (shown.next()) |e| if (e.value_ptr.revision > 0 and !source.pictures.map.contains(e.key_ptr.*)) {
            e.value_ptr.revision = 0;
            try self.tell(a, .{ .picture = .{ .slot = e.value_ptr.slot, .width = 0, .height = 0 } });
        };
        if (k.defines == source.defines) return;
        // One that was the same as the shell's may not be any more. Then what
        // refers to it has to be sent again.
        for (source.defined.keys(), source.defined.values()) |slot, when| if (when > k.defines) {
            const mine = k.slots.getPtr(slot) orelse continue;
            if (mine.* != slot or self.shares(source, slot)) continue;
            mine.* = try self.freshSlot();
            k.defines = 0;
        };
        for (source.defined.keys(), source.defined.values()) |slot, when| if (when > k.defines) {
            const mine = try self.slotOf(at, slot);
            if (mine == slot or mine == NOTHING) continue;
            const value = try carry(a, source.core.slots.get(slot).?.*, Slots{ .proxy = self, .known = at });
            try self.tell(a, .{ .define = .{ .slot = mine, .value = value } });
        };
        self.known.items[at].defines = source.defines;
    }

    // ── From the viewer ────────────────────────────────────────────

    /// Take a message from the viewer. An error ends that connection, but not
    /// those to the sources.
    pub fn receive(self: *Proxy, header: types.FrameHeader, payload: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        switch (header.msg_type) {
            .env, .update, .error_msg => {},
            else => return error.Unexpected,
        }
        const message = try self.session.decoder.decode(a, header.msg_type, payload);
        if (message == .error_msg) return self.session.handle(a, message);
        const seq: u32 = @truncate(header.seq);
        self.last = seq;
        if (message == .env) {
            try self.session.handle(a, message);
            try self.sync(seq);
            self.hear();
            return self.session.sender.answer(a, &self.session.out);
        }
        const updates = message.update.updates;
        if (updates.len > 64) return error.TooLarge;
        const own = try self.route(a, updates, seq);
        self.hear();
        try self.session.handle(a, .{ .update = .{ .updates = own } });
        if (self.key) |k| {
            self.key = null;
            if (!self.host.taken) try self.forward(k.source, k.update, &.{});
        }
        try self.sync(null);
        // What scrolls in a source is not in what the shell got.
        for (updates) |u| if (u.slot == cells.scroll) return self.session.sender.answer(a, &self.session.out);
    }

    /// Something in a source may have changed. Call it on every proxy after
    /// giving messages to a source, taking one over or closing one.
    pub fn refresh(self: *Proxy) !void {
        const changed = for (self.mounts.items) |m| {
            if (m.source) |s| if (s.revision != m.revision) break true;
        } else false;
        self.hear();
        if (changed) try self.session.step(.none, null);
        try self.sync(null);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        try self.session.sender.answer(arena.allocator(), &self.session.out);
    }

    /// Build again, for example after a change of the shell's own data, or with
    /// `.frame` when the time that `wait` gave has passed.
    pub fn step(self: *Proxy, event: ui_mod.Event) !void {
        try self.session.step(event, null);
        try self.sync(null);
    }

    /// How many milliseconds from now to call `step(.frame)`, or null.
    pub fn wait(self: *const Proxy) ?f64 {
        var out = self.host.wait();
        const now = self.seen().time orelse return out;
        for (self.mounts.items) |m| if (m.drives) {
            var it = m.source.?.core.subscriptions.valueIterator();
            while (it.next()) |s| if (s.deadline_ms) |ms| {
                out = @min(out orelse std.math.inf(f64), @max(0, @as(f64, @floatFromInt(ms)) - now));
            };
        };
        return out;
    }

    /// The source and its own ID of an element, if input for it goes there.
    fn owner(self: *const Proxy, id: ?u32) ?struct { source: *Source, id: u32 } {
        const found = self.owners.get(id orelse return null) orelse return null;
        const m = self.mounts.items[found.mount];
        return if (m.drives) .{ .source = m.source.?, .id = found.id } else null;
    }

    /// The source that covers a point, whatever is there in it.
    fn sourceAt(self: *const Proxy, x: f32, y: f32) ?*Source {
        const f = if (self.host.frame) |*f| f else return null;
        const window = f.router(0).windowAt(x, y) orelse return null;
        for (self.mounts.items) |m| if (m.drives and m.node == f.layers.items[window].root.id) return m.source;
        return null;
    }

    /// Send each part of the viewer's message where it belongs. Returns what
    /// the shell should see. It follows the focus and the pointer everywhere,
    /// because its own controls lose them to the sources.
    fn route(self: *Proxy, a: Allocator, updates: []const types.CellUpdateWire, seq: u32) ![]const types.CellUpdateWire {
        var own: std.ArrayList(types.CellUpdateWire) = .empty;
        const now = self.seen().time;
        var pointer = false;
        var tab = false;
        for (updates) |u| {
            if (u.value != .raw) return error.BadValue;
            if (u.slot == cells.pointer) pointer = true;
            if (u.slot == cells.key) if (remote.string(u.value.raw, "key")) |name| {
                tab = tab or std.ascii.eqlIgnoreCase(name, "Tab");
            };
            if (u.slot == cells.modifiers) self.modifiers = remote.whole(u.value.raw, "modifiers") orelse 0;
        }
        for (updates) |u| {
            const v = u.value.raw;
            const node = if (remote.whole(v, "target")) |id| (if (self.local != null) id else self.session.sender.appId(id)) else null;
            const to = self.owner(node);
            const theirs = if (node) |id| self.owners.contains(id) else false;
            switch (u.slot) {
                cells.scroll => if (to) |t| {
                    try self.forward(t.source, u, &.{.{ .key = "target", .value = .{ .number = @floatFromInt(t.id) } }});
                    // Until it has answered, the viewer shows its own guess.
                    if (self.local == null and t.source.answered != null) try self.expect(t.source, seq, 1);
                },
                cells.text => if (to) |t| {
                    const value = remote.string(v, "text") orelse return error.BadValue;
                    // The viewer shows it, so only what differs is to be sent.
                    if (self.local == null) try self.session.sender.note(remote.whole(v, "target").?, value);
                    if (t.source.mirror.tree.node_index.get(t.id)) |n| try n.setEditedValue(value);
                    try self.forward(t.source, u, &.{.{ .key = "target", .value = .{ .number = @floatFromInt(t.id) } }});
                },
                cells.focus => if (to) |t| {
                    if (self.focused != t.source) if (self.focused) |old| try old.focus(null, now);
                    self.focused = t.source;
                    self.active = t.source;
                    // Which element Tab goes to is for the viewer to say. The
                    // app does not know what is around it.
                    if (tab) try t.source.focus(t.id, now) else try self.forward(t.source, u, &.{.{ .key = "target", .value = .{ .number = @floatFromInt(t.id) } }});
                },
                cells.pointer => try self.point(u, if (to) |t| .{ t.source, t.id } else null),
                cells.click => if (to) |t| {
                    const place = self.within(t.source, v) orelse .{ 0, 0 };
                    try self.forward(t.source, u, &.{
                        .{ .key = "target", .value = .{ .number = @floatFromInt(t.id) } },
                        .{ .key = "x", .value = .{ .number = place[0] } },
                        .{ .key = "y", .value = .{ .number = place[1] } },
                    });
                },
                cells.key => {
                    // Nothing has the focus: the app that was used last.
                    const source = if (to) |t| t.source else if (remote.whole(v, "target") == null) self.active else null;
                    if (source) |s| if (!tab) {
                        var update = u;
                        const fields = try a.dupe(expr.RawField, v.fields);
                        for (fields) |*f| if (std.mem.eql(u8, f.key, "target")) {
                            f.value = if (to) |t| .{ .number = @floatFromInt(t.id) } else .null_val;
                        };
                        update.value = .{ .raw = .{ .fields = fields } };
                        self.key = .{ .source = s, .update = update };
                    };
                },
                else => {},
            }
            const mine = switch (u.slot) {
                cells.scroll, cells.text => !theirs,
                cells.click => !theirs or pointer,
                else => true,
            };
            if (mine) try own.append(a, u);
        }
        return own.items;
    }

    fn point(self: *Proxy, u: types.CellUpdateWire, target: ?struct { *Source, u32 }) !void {
        const x = remote.number(u.value.raw, "x") orelse return error.BadValue;
        const y = remote.number(u.value.raw, "y") orelse return error.BadValue;
        const down = (remote.whole(u.value.raw, "buttons") orelse 0) != 0;
        // What was pressed has the pointer until it is let go.
        const to = if (self.pressed) self.held else if (target) |t| t[0] else self.sourceAt(x, y);
        if (down and !self.pressed) {
            self.held = to;
            if (to != null) self.active = to;
        }
        self.pressed = down;
        if (self.over != to) if (self.over) |old| try old.write(cells.pointer, &.{
            .{ .key = "x", .value = .{ .number = -1 } }, .{ .key = "y", .value = .{ .number = -1 } },
            .{ .key = "target", .value = .null_val },    .{ .key = "buttons", .value = .{ .number = 0 } },
        }, self.seen().time);
        self.over = to;
        if (!down) self.held = null;
        const s = to orelse return;
        const place = self.within(s, u.value.raw) orelse return;
        const id = if (target) |t| if (t[0] == s) t[1] else null else null;
        try self.forward(s, u, &.{
            .{ .key = "x", .value = .{ .number = place[0] } },
            .{ .key = "y", .value = .{ .number = place[1] } },
            .{ .key = "target", .value = if (id) |n| .{ .number = @floatFromInt(n) } else .null_val },
        });
    }

    /// A point of the viewer in the source's own window.
    fn within(self: *const Proxy, source: *const Source, v: expr.RawObject) ?[2]f64 {
        const x = remote.number(v, "x") orelse return null;
        const y = remote.number(v, "y") orelse return null;
        for (self.mounts.items) |m| if (m.drives and m.source == source) return .{ x - m.rect.x, y - m.rect.y };
        return null;
    }

    /// Write a cell of the source, with some of its fields replaced.
    fn forward(self: *Proxy, source: *Source, u: types.CellUpdateWire, with: []const expr.RawField) !void {
        const now = self.seen().time;
        if (u.slot == cells.pointer or u.slot == cells.key or u.slot == cells.click) if (source.core.modifiers != self.modifiers) {
            source.core.modifiers = self.modifiers;
            try source.write(cells.modifiers, &.{.{ .key = "modifiers", .value = .{ .number = @floatFromInt(self.modifiers) } }}, now);
        };
        var fields: [7]expr.RawField = undefined;
        var n: usize = 0;
        for (u.value.raw.fields) |f| {
            if (std.mem.eql(u8, f.key, "seq")) continue;
            if (n == fields.len) return error.TooLarge;
            fields[n] = f;
            for (with) |w| if (std.mem.eql(u8, w.key, f.key)) {
                fields[n].value = w.value;
            };
            n += 1;
        }
        try source.write(u.slot, fields[0..n], now);
    }

    // ── To the sources ─────────────────────────────────────────────

    /// The message that the source gets next, or in `ahead` messages, is part
    /// of what the viewer said in `viewer`.
    fn expect(self: *Proxy, source: *Source, viewer: u32, ahead: u32) !void {
        const seq = @as(u32, @truncate(source.outbox.seq)) +% ahead;
        if (self.waiting.getLastOrNull()) |w| if (w.source == source and w.viewer == viewer and w.seq == seq) return;
        // It does not answer any more. The others should not wait for it.
        if (self.waiting.items.len >= MAX_WAITING) self.waiting.clearRetainingCapacity();
        try self.waiting.append(self.gpa, .{ .viewer = viewer, .source = source, .seq = seq });
    }

    /// The viewer's messages are answered up to the first one that some source
    /// has not answered yet.
    fn hear(self: *Proxy) void {
        var i = self.waiting.items.len;
        while (i > 0) {
            i -= 1;
            const w = self.waiting.items[i];
            const done = w.source.lost or w.source.driver != self or (w.source.answered != null and reached(w.seq, w.source.answered.?));
            if (done) _ = self.waiting.orderedRemove(i);
        }
        const last = self.last orelse return;
        self.session.sender.heard = if (self.waiting.items.len > 0) self.waiting.items[0].viewer -% 1 else last;
    }

    /// Tell the sources what this frame means for them: their size, the focus
    /// and the preferences. `asked` is the viewer's message that led to it, if
    /// the answer to that should wait for them.
    fn sync(self: *Proxy, asked: ?u32) !void {
        const f = if (self.host.frame) |*f| f else return;
        const now = self.seen().time;
        for (self.known.items) |k| if (k.source.driver == self) {
            for (self.mounts.items) |m| {
                if (m.source == k.source and m.drives) break;
            } else {
                // Not shown any more, or lost. Someone else may have it.
                k.source.driver = null;
                k.source.revision += 1;
                inline for (.{ "over", "held", "active" }) |name| if (@field(self, name) == k.source) {
                    @field(self, name) = null;
                };
            }
        };
        for (self.mounts.items) |*m| {
            // Another viewer may have taken it since this was built.
            if (m.drives and m.source.?.driver != self) m.drives = false;
            if (!m.drives) continue;
            const s = m.source.?;
            m.rect = f.bounds(m.node) orelse continue;
            const width: u32 = @intFromFloat(std.math.clamp(@round(m.rect.width), 1, 1 << 16));
            const height: u32 = @intFromFloat(std.math.clamp(@round(m.rect.height), 1, 1 << 16));
            if (s.width != width or s.height != height) {
                if (s.answered != null) if (asked) |seq| try self.expect(s, seq, 1);
                try s.resize(width, height);
                // Only those who look on need to hear of it.
                m.revision = s.revision;
            }
            const v = self.seen();
            try s.measure(v.stack, now);
            try s.prefer(cells.scheme, .{ .string = if (self.host.viewer.core.theme_is_dark) "dark" else "light" }, now);
            try s.prefer(cells.motion, .{ .string = if (v.still) "reduce" else "no-preference" }, now);
            try s.prefer(cells.main, .{ .string = @tagName(v.main) }, now);
            if (s.core.subscriptions.contains(cells.zone) or s.core.subscriptions.contains(cells.offset) or s.core.subscriptions.contains(cells.hours)) {
                // Then this one has to know, too.
                if (!self.host.clocked) {
                    self.host.clocked = true;
                    if (self.local == null) try self.session.supply();
                }
                if (!std.mem.eql(u8, s.zone.items, v.clock.zone)) {
                    try s.prefer(cells.zone, .{ .string = "" }, null);
                    s.zone.clearRetainingCapacity();
                    try s.zone.appendSlice(self.gpa, v.clock.zone);
                }
                try s.prefer(cells.zone, .{ .string = s.zone.items }, now);
                try s.prefer(cells.offset, .{ .number = @floatFromInt(v.clock.offset) }, now);
                try s.prefer(cells.hours, .{ .number = if (v.clock.twelve) 12 else 24 }, now);
            }
        }
        // The shell may have moved the focus, or a dialog in a source may have.
        const to = self.owner(self.host.viewer.core.focus_node);
        const source = if (to) |t| t.source else null;
        if (self.focused != source) {
            if (self.focused) |old| if (!old.lost and (old.driver == self or old.driver == null)) try old.focus(null, now);
            if (to) |t| try t.source.focus(t.id, now);
            self.focused = source;
        }
        if (source != null) self.active = source;
        for (self.known.items) |k| if (!k.source.lost) try k.source.flush(now);
    }
};

/// Puts the tree of a source into the frame that is being built.
const Graft = struct {
    proxy: *Proxy,
    ui: *Ui,
    known: usize,
    mount: u32,
    drives: bool,
    o: Mount,
    /// The source's elements, by its own IDs.
    ids: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    referring: std.ArrayList(*Node) = .empty,

    fn tree(g: *Graft, root: *const Node) !?*Node {
        const out = try g.node(root);
        for (g.referring.items) |n| n.extra = try remote.remap(g.ui.arena, n.extra, Theirs{ .map = &g.ids });
        return out;
    }

    fn node(g: *Graft, src: *const Node) !?*Node {
        const a = g.ui.arena;
        const map: Slots = .{ .proxy = g.proxy, .known = g.known };
        var it: Node = .{ .id = src.id, .node_type = src.node_type, .props = try carry(a, src.props, map), .look = &types.no_look, .extra = &types.no_extra, .children = .empty, .computed_layout = null, .allocator = a };
        if (src.look != &types.no_look) {
            const look = try a.create(types.Look);
            look.* = try carry(a, src.look.*, map);
            it.look = look;
        }
        if (src.extra != &types.no_extra) {
            const extra = try a.create(types.Extra);
            extra.* = try carry(a, src.extra.*, map);
            if (extra.style) |slot| extra.style = try map.of(slot);
            // Data records do not go through a proxy yet.
            extra.schema = null;
            it.extra = extra;
        }
        if (g.o.filter) |f| if (!f.call(f.ctx, &it)) return null;
        if (!g.drives) try remote.quiet(a, it.node_type, &it.props);
        const out = g.ui.loose(src.id, it.node_type);
        out.props = it.props;
        out.look = it.look;
        out.extra = it.extra;
        if (it.extra != &types.no_extra) try g.referring.append(a, out);
        try g.ids.put(a, src.id, out.id);
        try g.proxy.owners.put(g.proxy.gpa, out.id, .{ .mount = g.mount, .id = src.id });
        try out.children.ensureTotalCapacityPrecise(a, src.children.items.len);
        for (src.children.items) |child| if (try g.node(child)) |c| out.children.appendAssumeCapacity(c);
        return out;
    }
};

/// Elements of a source, and what they are here.
const Theirs = struct {
    map: *const std.AutoHashMapUnmanaged(u32, u32),

    pub fn id(self: Theirs, v: u32) u32 {
        return if (v == 0) 0 else self.map.get(v) orelse NOTHING;
    }
};

const Slots = struct {
    proxy: *Proxy,
    known: usize,

    fn of(self: Slots, slot: u32) Allocator.Error!u32 {
        return self.proxy.slotOf(self.known, slot);
    }
};

/// A copy in `a` with the viewer's numbers for slots.
fn carry(a: Allocator, v: anytype, map: Slots) Allocator.Error!@TypeOf(v) {
    const T = @TypeOf(v);
    if (T == types.ColorRef) return if (v == .slot) .{ .slot = try map.of(v.slot) } else .{ .literal = try a.dupe(u8, v.literal) };
    if (T == types.Picture) return if (v == .slot) .{ .slot = try map.proxy.pictureOf(map.known, v.slot) } else v;
    if (T == expr.Expr) if (reference(v)) |slot| {
        const args = try a.alloc(expr.CellValue, 1);
        args[0] = .{ .number = @floatFromInt(try map.of(slot)) };
        return .{ .op = "ref", .args = args };
    };
    switch (@typeInfo(T)) {
        .bool, .int, .float, .@"enum", .void => return v,
        .optional => return if (v) |x| try carry(a, x, map) else null,
        .pointer => |p| {
            if (p.child == u8) return try a.dupe(u8, v);
            const out = try a.alloc(p.child, v.len);
            for (out, v) |*to, x| to.* = try carry(a, x, map);
            return out;
        },
        .array => {
            var out: T = undefined;
            for (&out, v) |*to, x| to.* = try carry(a, x, map);
            return out;
        },
        .@"struct" => |s| {
            // Bits have no parts to copy.
            if (s.layout == .@"packed") return v;
            var out: T = undefined;
            inline for (s.fields) |f| @field(out, f.name) = try carry(a, @field(v, f.name), map);
            return out;
        },
        .@"union" => switch (v) {
            inline else => |x, tag| return @unionInit(T, @tagName(tag), try carry(a, x, map)),
        },
        else => @compileError("cannot copy " ++ @typeName(T)),
    }
}

fn reference(e: expr.Expr) ?u32 {
    if (!std.mem.eql(u8, e.op, "ref") or e.args.len != 1 or e.args[0] != .number) return null;
    const n = e.args[0].number;
    return if (n >= 0 and n < NOTHING) @intFromFloat(n) else null;
}

fn refersToApp(v: expr.CellValue) bool {
    switch (v) {
        .expr => |e| {
            if (reference(e)) |slot| return slot >= slots.APP_SLOT_MIN;
            for (e.args) |x| if (refersToApp(x)) return true;
        },
        .compound => |c| for (c.entries) |x| if (refersToApp(x.value)) return true,
        else => {},
    }
    return false;
}
