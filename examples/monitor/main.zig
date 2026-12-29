//! An app in two parts. This one runs on the computer that it is about, for
//! example over SSH: `ssh server viewport-monitor` with a terminal (-t). It
//! offers the other part, `front.zig`, to the terminal, which runs it beside the
//! user. In a terminal without apps it prints the same as text. Linux only.
const std = @import("std");
const vp = @import("viewport");
const c = std.c;

const Reading = struct { host: []const u8, load: f32, cores: u32, used: f32, memory: f32 };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    var out_buffer: [512]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    const ch = (try vp.offer.offer(gpa, @embedFile("front"), &.{})) orelse {
        const r = try read(init.arena.allocator(), init.io);
        try out.interface.print("{s}: {d:.2} of {d} processors, {d:.1} of {d:.1} GB\n", .{ r.host, r.load, r.cores, r.used, r.memory });
        return out.interface.flush();
    };
    defer ch.close();
    var pace: i32 = 1000;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    while (true) {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        try ch.send(try std.json.Stringify.valueAlloc(a, try read(a, init.io), .{}));
        // The app says how often it wants to know.
        if (try ch.ready(pace)) {
            const said = (try ch.receive()) orelse return;
            pace = std.math.clamp(std.fmt.parseInt(i32, said, 10) catch pace, 100, 10_000);
        }
    }
}

fn read(a: std.mem.Allocator, io: std.Io) !Reading {
    const host = try whole(a, io, "/proc/sys/kernel/hostname");
    const load = try whole(a, io, "/proc/loadavg");
    const memory = try whole(a, io, "/proc/meminfo");
    const all = field(memory, "MemTotal:");
    return .{
        .host = std.mem.trim(u8, host, "\n"),
        .load = try std.fmt.parseFloat(f32, std.mem.sliceTo(load, ' ')),
        .cores = @intCast(try std.Thread.getCpuCount()),
        .used = all - field(memory, "MemAvailable:"),
        .memory = all,
    };
}

/// These files say that they are empty, so their size is no help.
fn whole(a: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var reader = file.readerStreaming(io, &.{});
    return reader.interface.allocRemaining(a, .limited(64 << 10));
}

/// In GB.
fn field(text: []const u8, name: []const u8) f32 {
    const at = std.mem.indexOf(u8, text, name) orelse return 0;
    var words = std.mem.tokenizeScalar(u8, text[at + name.len ..], ' ');
    return (std.fmt.parseFloat(f32, words.next() orelse return 0) catch 0) / (1 << 20);
}
