//! App-side collection primitives. Keep keys, sorting, filtering and data in
//! the app. A frame pays for the visible VNodes and their constraint edges.
const std = @import("std");
const types = @import("../core/types.zig");
const VNode = types.VNode;
const Rule = types.SizeRule;
const Allocator = std.mem.Allocator;

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Virtualize a fixed-pitch list. Keep the total offset in double precision,
/// passing only a local offset to the renderer even near the billionth row.
/// Reconfigure on resize or after filtering. Indices are zero-based.
pub const Window = struct {
    count: u32 = 0,
    pitch: f32 = 1,
    height: f32 = 0,
    offset: f64 = 0,

    pub const Slice = struct {
        first: u32,
        end: u32,
        scroll_top: f32,
    };

    pub fn configure(self: *Window, count: u32, pitch: f32, height: f32) void {
        self.count = count;
        self.pitch = if (std.math.isFinite(pitch)) @max(1, pitch) else 1;
        self.height = if (std.math.isFinite(height)) @max(0, height) else 0;
        self.scroll(0);
    }

    pub fn limit(self: Window) f64 {
        return @max(0, self.y(self.count) - self.height);
    }

    pub fn scroll(self: *Window, delta: f64) void {
        if (std.math.isFinite(delta)) self.offset = std.math.clamp(self.offset + delta, 0, self.limit());
    }

    fn y(self: Window, row: u32) f64 {
        return @as(f64, @floatFromInt(row)) * self.pitch;
    }

    fn index(self: Window, position: f64) u32 {
        return @intFromFloat(@min(@as(f64, @floatFromInt(self.count)), position));
    }

    /// Build [first, end) with the given number of spare rows on either
    /// side. Set the surrounding scroll node's scroll_top to the result.
    pub fn visible(self: Window, spare: u32) Slice {
        const at = self.index(@floor(self.offset / self.pitch));
        if (self.height <= 0) return .{ .first = at, .end = at, .scroll_top = 0 };
        const first = at -| spare;
        const end = self.index(@ceil((self.offset + self.height) / self.pitch));
        return .{ .first = first, .end = @min(self.count, end +| spare), .scroll_top = @floatCast(self.offset - self.y(first)) };
    }

    pub fn reveal(self: *Window, row: u32) void {
        if (row >= self.count) return;
        const top = self.y(row);
        const low = top - @max(0, self.height - self.pitch);
        self.offset = std.math.clamp(self.offset, low, top);
        self.scroll(0);
    }

    /// Return a new index only for navigation keys. The caller owns the
    /// active key so that sorting and filtering needn't change identity.
    pub fn navigate(self: *Window, current: u32, key: []const u8) ?u32 {
        if (self.count == 0) return null;
        const page = @max(1, self.index(@floor(self.height / self.pitch)));
        const last = self.count - 1;
        const at = @min(current, last);
        const next = if (eq(key, "Home")) 0 else if (eq(key, "End")) last else if (eq(key, "ArrowUp")) at -| 1 else if (eq(key, "ArrowDown")) @min(last, at + 1) else if (eq(key, "PageUp")) at -| page else if (eq(key, "PageDown")) @min(last, at +| page) else return null;
        self.reveal(next);
        return next;
    }
};

pub const Track = union(enum) {
    fixed: f32,
    fraction: f32,
    /// Widest intrinsic cell among the supplied rows (including headers).
    fit,
};

/// Share tracks across ordinary rows including a separately pinned header.
/// Use the same horizontal insets for every row. Fit columns add 2n-1 edges
/// instead of duplicating n intrinsic references in each of n cells.
/// Only modifies layout. The caller chooses roles and retains all styling.
pub fn grid(arena: Allocator, rows: []VNode, tracks: []const Track, gap: f32) !void {
    if (!std.math.isFinite(gap) or gap < 0) return error.InvalidGap;
    for (rows) |r| if (r.children.len != tracks.len) return error.WrongColumnCount;
    for (tracks) |track| switch (track) {
        .fixed, .fraction => |v| if (!std.math.isFinite(v) or v <= 0) return error.InvalidTrack,
        .fit => {},
    };
    if (rows.len == 0) return;
    for (rows) |*row| {
        row.props.direction = .row;
        row.props.gap = gap;
    }
    for (tracks, 0..) |track, col| {
        const refs = if (track == .fit) try arena.alloc(Rule, rows.len) else null;
        for (rows, 0..) |row, i| {
            const cell = &row.children[col];
            const p = &cell.props;
            p.width = null;
            p.flex = null;
            p.size_rules = null;
            switch (track) {
                .fixed => |width| p.width = .{ .number = width },
                .fraction => |weight| p.flex = weight,
                .fit => {
                    refs.?[i] = .{ .source = .{ .natural_of = cell.id } };
                    p.size_rules = if (i == 0) refs.? else try arena.dupe(Rule, &.{.{ .bound = .equal, .source = .{ .width_of = rows[0].children[col].id } }});
                },
            }
        }
    }
}

/// Preorder outline. The app owns the expansion bits alongside stable keys,
/// so selection survives collapse, insertions and reorderings.
pub const Branch = struct {
    level: u16,
    open: bool = false,

    pub fn parent(items: []const Branch, index: usize) ?usize {
        if (index >= items.len or items[index].level == 0) return null;
        var i = index;
        while (i > 0) {
            i -= 1;
            if (items[i].level < items[index].level) return i;
        }
        return null;
    }

    pub fn hasChildren(items: []const Branch, i: usize) bool {
        return i < items.len and i + 1 < items.len and items[i + 1].level > items[i].level;
    }

    /// Reject skipped levels. Returns indices into the original slice,
    /// ready to pass through Window before constructing any row nodes.
    pub fn flatten(a: Allocator, items: []const Branch) ![]usize {
        var order: std.ArrayList(usize) = .empty;
        errdefer order.deinit(a);
        var max: u16 = 0;
        for (items, 0..) |item, i| {
            if (item.level > (if (i == 0) 0 else items[i - 1].level +| 1)) return error.SkippedLevel;
            if (item.level > max) continue;
            try order.append(a, i);
            max = if (item.open) item.level +| 1 else item.level;
        }
        return order.toOwnedSlice(a);
    }

    /// Left collapses or goes to the parent. Right expands or descends.
    /// Use Window.navigate over the flattened indices for other keys.
    pub fn horizontal(items: []Branch, index: usize, key: []const u8) ?usize {
        if (index >= items.len) return null;
        const branch = hasChildren(items, index);
        if (eq(key, "ArrowLeft")) {
            if (branch and items[index].open) {
                items[index].open = false;
                return index;
            }
            return parent(items, index) orelse index;
        }
        if (eq(key, "ArrowRight")) {
            if (branch) {
                if (items[index].open) return index + 1;
                items[index].open = true;
            }
            return index;
        }
        return null;
    }
};

test "virtualization keeps fractional offsets and small frame sizes in large lists" {
    var w = Window{};
    w.configure(1_000_000_000, 27.5, 200);
    w.scroll(27_499_999_312.75);
    const slice = w.visible(2);
    try std.testing.expectEqual(999_999_973, slice.first);
    try std.testing.expectEqual(12, slice.end - slice.first);
    try std.testing.expectEqual(55.25, slice.scroll_top);
    try std.testing.expectEqual(@as(?u32, 999_999_999), w.navigate(0, "End"));
    try std.testing.expectEqual(w.limit(), w.offset);
    try std.testing.expectEqual(@as(?u32, 999_999_992), w.navigate(w.count - 1, "PageUp"));
    w.configure(3, 32, 200);
    try std.testing.expectEqual(0, w.offset);
    try std.testing.expectEqual(3, w.visible(8).end);
    w.configure(0, 0, 0);
    try std.testing.expectEqual(null, w.navigate(0, "Home"));
}

test "outline retains child expansion across ancestor toggles" {
    var tree = [_]Branch{ .{ .level = 0 }, .{ .level = 1, .open = true }, .{ .level = 2 }, .{ .level = 1 }, .{ .level = 0 } };
    const a = std.testing.allocator;
    const visible = try Branch.flatten(a, &tree);
    defer a.free(visible);
    try std.testing.expectEqualSlices(usize, &.{ 0, 4 }, visible);
    try std.testing.expectEqual(@as(?usize, 0), Branch.horizontal(&tree, 0, "ArrowRight"));
    try std.testing.expectEqual(@as(?usize, 1), Branch.horizontal(&tree, 0, "ArrowRight"));
    const expanded = try Branch.flatten(a, &tree);
    defer a.free(expanded);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2, 3, 4 }, expanded);
    try std.testing.expectEqual(@as(?usize, 1), Branch.horizontal(&tree, 2, "ArrowLeft"));
    try std.testing.expectEqual(@as(?usize, 1), Branch.horizontal(&tree, 1, "ArrowLeft"));
    try std.testing.expectEqual(@as(?usize, 0), Branch.horizontal(&tree, 1, "ArrowLeft"));
    try std.testing.expectError(error.SkippedLevel, Branch.flatten(a, &.{.{ .level = 2 }}));
}
