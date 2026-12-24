//! App-side behavior for a select-only dropdown. The host places the
//! listbox in a separate layer, so a narrow panel never clips it.
const std = @import("std");
const types = @import("../core/types.zig");
const Controls = @import("controls.zig").Controls;
const Rect = types.ComputedLayout;

pub const Dropdown = struct {
    /// Stable ID of the listbox. Options use the next two IDs per item.
    id: u32,
    labels: []const []const u8,
    name: []const u8,
    selected: usize = 0,
    highlight: ?usize = null,
    row_height: f32 = 36,
    first: usize = 0,
    visible: usize = 0,

    pub const Result = union(enum) { ignored, moved, dismissed, chosen: usize };

    pub fn open(self: *Dropdown) void {
        if (self.labels.len == 0) return;
        self.highlight = @min(self.labels.len - 1, self.selected);
        self.reveal();
    }

    pub fn close(self: *Dropdown) void {
        self.highlight = null;
    }

    pub fn optionId(self: Dropdown, index: usize) u32 {
        return self.id + 1 + @as(u32, @intCast(2 * index));
    }

    pub fn indexOf(self: Dropdown, id: u32) ?usize {
        if (id <= self.id or (id - self.id) % 2 == 0) return null;
        const index = (id - self.id - 1) / 2;
        return if (index < self.labels.len) index else null;
    }

    fn reveal(self: *Dropdown) void {
        const i = self.highlight orelse return;
        if (self.visible == 0) return;
        self.first = @min(self.first, i, self.labels.len -| self.visible);
        self.first = @max(self.first, (i + 1) -| self.visible);
    }

    pub fn choose(self: *Dropdown, index: usize) Result {
        if (index >= self.labels.len) return .ignored;
        self.selected = index;
        self.close();
        return .{ .chosen = index };
    }

    pub fn key(self: *Dropdown, name: []const u8) Result {
        const h = self.highlight orelse return .ignored;
        const len = self.labels.len;
        if (eq(name, "Escape") or eq(name, "Tab")) {
            self.close();
            return .dismissed;
        }
        if (eq(name, "Enter") or eq(name, " ") or eq(name, "Space")) return self.choose(h);
        self.highlight = if (eq(name, "ArrowDown")) (h + 1) % len else if (eq(name, "ArrowUp")) (h + len - 1) % len else if (eq(name, "Home")) 0 else if (eq(name, "End")) len - 1 else search: {
            if ((std.unicode.utf8CountCodepoints(name) catch 0) != 1) return .ignored;
            for (1..len + 1) |k| {
                const i = (h + k) % len;
                if (std.ascii.startsWithIgnoreCase(self.labels[i], name)) break :search i;
            }
            return .ignored;
        };
        self.reveal();
        return .moved;
    }

    /// Fit below if possible, otherwise flip above. A small window
    /// displays a moving range which always includes the active option.
    pub fn place(self: *Dropdown, anchor: Rect, width: f32, height: f32, preferred_width: f32) Rect {
        const margin: f32 = 6;
        const gap: f32 = 4;
        const w = @min(@max(anchor.width, preferred_width), @max(0, width - 2 * margin));
        const above = anchor.y - gap - margin;
        const below = height - (anchor.y + anchor.height + gap + margin);
        const wanted = 10 + self.row_height * @as(f32, @floatFromInt(self.labels.len));
        const flip = wanted > below and above > below;
        const available = @max(0, if (flip) above else below);
        self.visible = @min(self.labels.len, @max(1, @as(usize, @intFromFloat(@max(0, @floor((available - 10) / self.row_height))))));
        self.reveal();
        const h = @min(@max(0, height - 2 * margin), 10 + self.row_height * @as(f32, @floatFromInt(self.visible)));
        return .{
            .x = @max(margin, @min(anchor.x, width - margin - w)),
            .y = @max(margin, @min(if (flip) anchor.y - gap - h else anchor.y + anchor.height + gap, height - margin - h)),
            .width = w,
            .height = h,
        };
    }

    pub fn list(self: Dropdown, c: Controls) !types.VNode {
        const children = try c.arena.alloc(types.VNode, self.visible);
        for (children, self.first..) |*child, i| {
            child.* = try c.listItem(self.optionId(i), .{ .label = self.labels[i], .states = if (self.selected == i) &.{"selected"} else &.{} });
            child.props.tab_index = if (self.highlight == i) 0 else -1;
            child.props.height = .{ .number = self.row_height };
        }
        const Token = @import("../core/slots.zig").TokenSlot;
        return .{ .id = self.id, .node_type = .box, .props = .{
            .role = .listbox,
            .name = self.name,
            .padding = .{ .uniform = 4 },
            .border_radius = 8,
            .background = .token(Token.surface_raised),
            .border = .{ .width = .{ .uniform = 1 }, .color = .token(Token.border) },
        }, .children = children };
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

test "dropdown flips, stays on screen and follows keyboard focus" {
    const t = std.testing;
    var d: Dropdown = .{ .id = 110, .name = "Siding", .labels = &.{ "Lap", "Brick", "Panels", "Stone", "Wood" } };
    d.open();
    const box = d.place(.{ .x = 250, .y = 129, .width = 60, .height = 30 }, 320, 180, 180);
    try t.expect(box.y + box.height < 129 and box.x + box.width < 320);
    try t.expect(d.visible == 3);
    _ = d.key("End");
    try t.expect(d.first == 2);
    _ = d.key("b");
    try t.expect(d.highlight == 1);
    try t.expect(d.key("Enter").chosen == 1 and d.highlight == null);
    d.open();
    _ = d.key("ArrowDown");
    try t.expect(d.key("Escape") == .dismissed and d.selected == 1);
    try t.expect(d.indexOf(d.optionId(2)) == 2);
}
