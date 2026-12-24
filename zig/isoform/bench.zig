//! Isoform elements against CBOR, for a table of 1,000 rows of 5 elements.
//! `zig build bench-isoform -Doptimize=ReleaseFast`
const std = @import("std");
const vp = @import("viewport");
const types = vp.types;
const el = @import("elements.zig");

fn table(a: std.mem.Allocator, rows: u32) !types.VNode {
    const list = try a.alloc(types.VNode, rows);
    for (list, 0..) |*row, i| {
        const id: u32 = @intCast(10 + i * 5);
        const cells = try a.alloc(types.VNode, 4);
        const texts = [4][]const u8{ try std.fmt.allocPrint(a, "Wall {d}", .{i}), try std.fmt.allocPrint(a, "{d} mm", .{2400 + i}), "Brick", "Exterior" };
        for (cells, texts, 1..) |*cell, text, k| cell.* = .{ .id = id + @as(u32, @intCast(k)), .node_type = .text, .children = &.{}, .props = .{
            .content = text,
            .size = 15,
            .color = .{ .slot = 12 },
            .line_height = 1.3,
            .text_overflow = .ellipsis,
            .flex = 1,
            .weight = if (k == 1) .semibold else null,
            .text_align = if (k == 2) .right else null,
        } };
        row.* = .{ .id = id, .node_type = .box, .children = cells, .props = .{
            .direction = .row,
            .gap = 8,
            .padding = .{ .axis = .{ 6, 12 } },
            .@"align" = .center,
            .background = .{ .slot = 3 },
            .border_radius = 6,
            .border = .{ .width = .{ .uniform = 1 }, .color = .{ .slot = 10 } },
            .interactive = .clickable,
            .role = .row,
            .name = texts[0],
        } };
    }
    return .{ .id = 1, .node_type = .scroll, .props = .{ .scroll_top = 0 }, .children = list };
}

fn median(io: std.Io, a: *std.heap.ArenaAllocator, context: anytype, comptime f: anytype) !u64 {
    var runs: [101]u64 = undefined;
    for (&runs) |*run| {
        _ = a.reset(.retain_capacity);
        const start = std.Io.Timestamp.now(io, .awake);
        try f(a.allocator(), context);
        run.* = @intCast(start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds);
    }
    std.mem.sort(u64, &runs, {}, std.sort.asc(u64));
    return runs[runs.len / 2] / 1000;
}

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    var work = std.heap.ArenaAllocator.init(init.gpa);
    defer work.deinit();
    const a = arena.allocator();
    const message: vp.encoding.WireMessage = .{ .tree = .{ .root = try table(a, 1000) } };
    const cbor = try vp.encoding.encodeMessage(a, message);
    var encoder: el.Encoder = .init(init.gpa);
    defer encoder.deinit();
    const iso = try encoder.tree(a, &message.tree.root);
    const S = struct {
        fn cborOut(w: std.mem.Allocator, m: vp.encoding.WireMessage) !void {
            std.mem.doNotOptimizeAway(try vp.encoding.encodeMessage(w, m));
        }
        fn cborIn(w: std.mem.Allocator, bytes: []const u8) !void {
            std.mem.doNotOptimizeAway(try vp.encoding.decodeMessage(w, bytes));
        }
        fn isoOut(w: std.mem.Allocator, x: struct { *el.Encoder, *const types.VNode }) !void {
            std.mem.doNotOptimizeAway(try x[0].tree(w, x[1]));
        }
        fn isoIn(w: std.mem.Allocator, bytes: []const u8) !void {
            var d: el.Decoder = .{};
            std.mem.doNotOptimizeAway(try d.tree(w, bytes));
        }
    };
    std.debug.print("5,001 elements      bytes   encode us   decode us\n", .{});
    std.debug.print("CBOR             {d:>8}  {d:>10}  {d:>10}\n", .{ cbor.len, try median(init.io, &work, message, S.cborOut), try median(init.io, &work, cbor, S.cborIn) });
    std.debug.print("Isoform          {d:>8}  {d:>10}  {d:>10}\n", .{ iso.len, try median(init.io, &work, .{ &encoder, &message.tree.root }, S.isoOut), try median(init.io, &work, iso, S.isoIn) });
}
