//! App-side command routing. A menu, toolbar, shortcut and an agent can
//! all ask for the same command. The same enabled check applies to each.
const std = @import("std");
const types = @import("../core/types.zig");

pub const Shortcut = struct {
    key: []const u8,
    /// "Primary" is Control or Command, as selected by the host.
    primary: bool = false,
    shift: bool = false,
    alt: bool = false,

    pub fn matches(self: Shortcut, key: []const u8, flags: u32) bool {
        const M = types.Modifiers;
        return self.primary == (flags & (M.control | M.meta) != 0) and
            self.shift == (flags & M.shift != 0) and self.alt == (flags & M.alt != 0) and
            std.ascii.eqlIgnoreCase(key, self.key);
    }
};

pub const Action = struct {
    name: []const u8,
    label: []const u8,
    shortcut: ?Shortcut = null,
    enabled: bool = true,
};

pub const Request = union(enum) {
    name: []const u8,
    key: struct { key: []const u8, modifiers: u32 },
    control: *const types.RenderNode,
};

/// Supply the innermost scope first. A disabled match shadows a more
/// general action, so it cannot be invoked via a different route.
pub fn resolve(scopes: []const []const Action, request: Request) ?Action {
    for (scopes) |scope| {
        for (scope) |action| {
            const match = switch (request) {
                .name => |name| std.mem.eql(u8, action.name, name),
                .key => |input| if (action.shortcut) |k| k.matches(input.key, input.modifiers) else false,
                .control => |n| std.mem.eql(u8, action.name, n.props.action orelse return null),
            };
            if (match) return if (action.enabled) action else null;
        }
    }
    return null;
}

test "actions have one enabled gate across input paths and nested scopes" {
    const local = [_]Action{.{ .name = "edit.undo", .label = "Undo", .enabled = false, .shortcut = .{ .key = "z", .primary = true } }};
    const global = [_]Action{.{ .name = "edit.undo", .label = "Undo", .shortcut = .{ .key = "z", .primary = true } }};
    const key = Request{ .key = .{ .key = "Z", .modifiers = types.Modifiers.meta } };
    try std.testing.expect(resolve(&.{ &local, &global }, key) == null);
    try std.testing.expect(resolve(&.{ &local, &global }, .{ .name = "edit.undo" }) == null);
    try std.testing.expectEqualStrings("edit.undo", resolve(&.{&global}, key).?.name);
}
