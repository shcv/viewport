//! App-side collection primitives. Keep keys, sorting, filtering and data in
//! the app. A frame pays for the rows on screen.
const std = @import("std");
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

    pub fn y(self: Window, row: u32) f64 {
        return @as(f64, @floatFromInt(row)) * self.pitch;
    }

    fn index(self: Window, position: f64) u32 {
        return @intFromFloat(@min(@as(f64, @floatFromInt(self.count)), position));
    }

    /// Build [first, end), which has at least `spare` rows more on either
    /// side, and enough for the distances before and after of `Ui.ahead`. Set
    /// the surrounding scroll node's scroll_top to the result.
    pub fn visible(self: Window, spare: u32, ahead: [2]f32) Slice {
        const at = self.index(@floor(self.offset / self.pitch));
        if (self.height <= 0) return .{ .first = at, .end = at, .scroll_top = 0 };
        const first = at -| @max(spare, self.rows(ahead[0]));
        const end = self.index(@ceil((self.offset + self.height) / self.pitch));
        return .{ .first = first, .end = @min(self.count, end +| @max(spare, self.rows(ahead[1]))), .scroll_top = @floatCast(self.offset - self.y(first)) };
    }

    fn rows(self: Window, distance: f32) u32 {
        return @intFromFloat(@ceil(std.math.clamp(distance, 0, 1e6) / self.pitch));
    }

    pub fn reveal(self: *Window, row: u32) void {
        if (row >= self.count) return;
        const top = self.y(row);
        const low = top - @max(0, self.height - self.pitch);
        self.offset = std.math.clamp(self.offset, low, top);
        self.scroll(0);
    }
};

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
    const slice = w.visible(2, .{ 0, 0 });
    try std.testing.expectEqual(999_999_973, slice.first);
    try std.testing.expectEqual(12, slice.end - slice.first);
    try std.testing.expectEqual(55.25, slice.scroll_top);
    w.reveal(999_999_999);
    try std.testing.expectEqual(w.limit(), w.offset);
    w.reveal(999_999_993);
    try std.testing.expectEqual(w.limit(), w.offset);
    w.reveal(0);
    try std.testing.expectEqual(0, w.offset);
    w.configure(3, 32, 200);
    try std.testing.expectEqual(0, w.offset);
    try std.testing.expectEqual(3, w.visible(8, .{ 0, 0 }).end);
    w.configure(0, 0, 0);
    w.reveal(0);
    try std.testing.expectEqual(0, w.visible(2, .{ 0, 0 }).end);
}

test "rows are built as far ahead as asked, in either direction" {
    var w = Window{};
    w.configure(1000, 10, 100);
    w.scroll(500);
    try std.testing.expectEqual(Window.Slice{ .first = 49, .end = 72, .scroll_top = 10 }, w.visible(1, .{ 5, 111 }));
    w.scroll(-480);
    try std.testing.expectEqual(Window.Slice{ .first = 0, .end = 13, .scroll_top = 20 }, w.visible(1, .{ 300, 0 }));
    w.scroll(1e9);
    try std.testing.expectEqual(1000, w.visible(1, .{ 0, std.math.floatMax(f32) }).end);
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
