//! What a viewer has to say to an app: cell updates and errors, collected from
//! a `ViewerCore` and written as frames. For the viewer itself (remote.zig),
//! and for a proxy, which is the viewer of the apps in it (source/proxy.zig).
const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("../core/types.zig");
const encoding = @import("../core/encoding.zig");
const wire = @import("../core/wire.zig");
const core_mod = @import("viewer_core.zig");

pub const Outbox = struct {
    gpa: Allocator,
    writes: std.ArrayList(types.CellUpdateWire) = .empty,
    errors: std.ArrayList(types.ErrorMessage) = .empty,
    waiting: std.heap.ArenaAllocator,
    /// Only what the user does is reported, not what a patch moves.
    listening: bool = false,
    failed: ?anyerror = null,
    /// The number of the last frame.
    seq: u64 = 0,

    pub fn init(gpa: Allocator) Outbox {
        return .{ .gpa = gpa, .waiting = .init(gpa) };
    }

    pub fn deinit(self: *Outbox) void {
        self.writes.deinit(self.gpa);
        self.errors.deinit(self.gpa);
        self.waiting.deinit();
    }

    /// Collect what `core` emits. Call it again whenever this may have moved.
    pub fn bind(self: *Outbox, core: *core_mod.ViewerCore) void {
        core.emit_fn = emitted;
        core.emit_ctx = self;
    }

    fn emitted(ctx: ?*anyopaque, msg: core_mod.OutMessage) void {
        const self: *Outbox = @ptrCast(@alignCast(ctx.?));
        self.keep(msg) catch |err| {
            self.failed = err;
        };
    }

    fn keep(self: *Outbox, msg: core_mod.OutMessage) !void {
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

    /// Append an UPDATE with everything written since the last call, and any
    /// errors to report. True if there was an UPDATE.
    pub fn flush(self: *Outbox, out: *std.ArrayList(u8)) !bool {
        if (self.failed) |err| return err;
        const any = self.writes.items.len > 0;
        if (any) try self.send(.{ .update = .{ .updates = self.writes.items } }, out);
        for (self.errors.items) |e| try self.send(.{ .error_msg = e }, out);
        self.writes.clearRetainingCapacity();
        self.errors.clearRetainingCapacity();
        _ = self.waiting.reset(.retain_capacity);
        return any;
    }

    /// Forget what was collected.
    pub fn drop(self: *Outbox) void {
        self.writes.clearRetainingCapacity();
        self.errors.clearRetainingCapacity();
        _ = self.waiting.reset(.retain_capacity);
    }

    pub fn send(self: *Outbox, msg: encoding.WireMessage, out: *std.ArrayList(u8)) !void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var encoder: encoding.Encoder = .init(self.gpa);
        defer encoder.deinit();
        const payload = try encoder.encode(arena.allocator(), msg);
        self.seq += 1;
        try out.appendSlice(self.gpa, &wire.encodeHeader(msg.messageType(), @intCast(payload.len), 0, self.seq));
        try out.appendSlice(self.gpa, payload);
    }
};
