//! What an app gets for each thing that it wants. A want names an interface,
//! and anything that satisfies it will do: the app cannot tell a camera from a
//! picture. So the user can always give less than was asked for.
const std = @import("std");
const Allocator = std.mem.Allocator;
const package = @import("package.zig");

pub const Interface = enum { files, camera, net, program, content };

pub const Provider = union(enum) {
    none,
    /// Files: a folder that only this app has. It is kept.
    own,
    /// Files: an empty folder that is deleted afterwards.
    temporary,
    /// Files: one of the user's.
    folder: struct { path: []const u8, write: bool = false },
    /// Camera: always this color.
    color: [3]u8,
    /// Camera: a picture, or a video from the start again and again.
    file: []const u8,
    /// Camera: a real one.
    device: []const u8,
    /// Camera: what a command writes, as raw pictures. Program: a command here
    /// that it talks to instead.
    command: []const u8,
    /// Net: only where the app came from.
    server,
    /// Net: these, with commas between.
    hosts: []const u8,
    /// Net: everything but this computer and those near it.
    internet,
    /// Net: answers from files in a folder.
    replies: []const u8,
    /// Program: the one that offered the app.
    offered,
    /// Content: the file that the user named after the app, or that something
    /// has the app show.
    given,

    pub fn fits(p: Provider, of: Interface) bool {
        return switch (p) {
            .none => true,
            .own, .temporary, .folder => of == .files,
            .color, .device => of == .camera,
            .file => of == .camera or of == .content,
            .given => of == .content,
            .command => of == .camera or of == .program,
            .server, .hosts, .internet, .replies => of == .net,
            .offered => of == .program,
        };
    }

    /// What of the user's an app can read or see with this.
    pub fn reveals(p: Provider, a: Allocator) !?[]const u8 {
        return switch (p) {
            .folder => |f| try std.fmt.allocPrint(a, "everything in {s}", .{f.path}),
            .device => "what the camera sees",
            .given => "the file that it shows",
            else => null,
        };
    }

    /// Who else an app can tell with this. `via` is where its program is.
    pub fn reaches(p: Provider, a: Allocator, from: []const u8, via: []const u8) !?[]const u8 {
        return switch (p) {
            .server => if (from.len > 0) from else null,
            .hosts => |h| h,
            .internet => "anyone on the internet",
            .offered => if (via.len > 0) try std.fmt.allocPrint(a, "the program that offers it, on {s}", .{via}) else null,
            else => null,
        };
    }

    pub fn eql(p: Provider, q: Provider) bool {
        if (std.meta.activeTag(p) != q) return false;
        return switch (p) {
            inline .none, .own, .temporary, .server, .internet, .offered, .given => true,
            .color => |c| std.mem.eql(u8, &c, &q.color),
            .folder => |f| f.write == q.folder.write and std.mem.eql(u8, f.path, q.folder.path),
            inline .file, .device, .command, .hosts, .replies => |s, tag| std.mem.eql(u8, s, @field(q, @tagName(tag))),
        };
    }

    pub fn dupe(p: Provider, a: Allocator) !Provider {
        return switch (p) {
            .folder => |f| .{ .folder = .{ .path = try a.dupe(u8, f.path), .write = f.write } },
            inline .file, .device, .command, .hosts, .replies => |s, tag| @unionInit(Provider, @tagName(tag), try a.dupe(u8, s)),
            else => p,
        };
    }

    /// As `read` takes it.
    pub fn write(p: Provider, a: Allocator) ![]const u8 {
        return switch (p) {
            .folder => |f| std.fmt.allocPrint(a, "folder:{s}{s}", .{ f.path, if (f.write) WRITE else "" }),
            .color => |c| std.fmt.allocPrint(a, "color:#{x:0>2}{x:0>2}{x:0>2}", .{ c[0], c[1], c[2] }),
            inline .file, .device, .command, .hosts, .replies => |s, tag| std.fmt.allocPrint(a, "{s}:{s}", .{ @tagName(tag), s }),
            inline else => |_, tag| @tagName(tag),
        };
    }

    /// For the user, after "Gets:".
    pub fn words(p: Provider, a: Allocator, from: []const u8) ![]const u8 {
        return switch (p) {
            .none => "nothing",
            .own => "a folder of its own",
            .temporary => "an empty folder, deleted afterwards",
            .folder => |f| std.fmt.allocPrint(a, "{s}, {s}", .{ f.path, if (f.write) "to read and change" else "only to read" }),
            .color => |c| std.fmt.allocPrint(a, "the color #{x:0>2}{x:0>2}{x:0>2}", .{ c[0], c[1], c[2] }),
            .file => |f| std.fmt.allocPrint(a, "the file {s}", .{f}),
            .given => "the file that you name after it",
            .device => |d| std.fmt.allocPrint(a, "the camera {s}", .{d}),
            .command => |s| std.fmt.allocPrint(a, "what the command \"{s}\" writes", .{s}),
            .server => if (from.len > 0) std.fmt.allocPrint(a, "only {s}, where it is from", .{from}) else "nothing, since it is from no server",
            .hosts => |h| std.fmt.allocPrint(a, "only {s}", .{h}),
            .internet => "the internet, but nothing on this network",
            .replies => |d| std.fmt.allocPrint(a, "answers from {s}", .{d}),
            .offered => "the program that offered it",
        };
    }
};

const WRITE = ",write";

/// What stands after "NAME=", or after "--dir" and the like. Paths, colors and
/// addresses also do without the word before the colon.
pub fn read(a: Allocator, of: Interface, text: []const u8) !Provider {
    if (text.len == 0) return error.Unclear;
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse text.len;
    const name = if (std.mem.eql(u8, text, "any")) "internet" else text[0..colon];
    if (std.meta.stringToEnum(std.meta.Tag(Provider), name)) |tag| {
        const rest = if (colon < text.len) text[colon + 1 ..] else "";
        const p: Provider = switch (tag) {
            .folder => folder: {
                const w = std.mem.endsWith(u8, rest, WRITE);
                break :folder .{ .folder = .{ .path = try absolute(a, if (w) rest[0 .. rest.len - WRITE.len] else rest), .write = w } };
            },
            .color => .{ .color = try color(rest) },
            .file => .{ .file = try absolute(a, rest) },
            .replies => .{ .replies = try absolute(a, rest) },
            .device => .{ .device = try absolute(a, rest) },
            .command => .{ .command = try a.dupe(u8, rest) },
            .hosts => .{ .hosts = try hosts(a, rest) },
            inline else => |plain| plain: {
                if (rest.len > 0) return error.Unclear;
                break :plain @unionInit(Provider, @tagName(plain), {});
            },
        };
        if (p == .command and rest.len == 0) return error.Unclear;
        if (!p.fits(of)) return error.OtherKind;
        return p;
    }
    return switch (of) {
        .files => read(a, of, try std.fmt.allocPrint(a, "folder:{s}", .{text})),
        .camera => if (text[0] == '#') .{ .color = try color(text) } else if (std.mem.startsWith(u8, text, "/dev/")) .{ .device = try a.dupe(u8, text) } else .{ .file = try absolute(a, text) },
        .net => .{ .hosts = try hosts(a, text) },
        .program => .{ .command = try a.dupe(u8, text) },
        .content => .{ .file = try absolute(a, text) },
    };
}

fn color(text: []const u8) ![3]u8 {
    if (text.len != 7 or text[0] != '#') return error.BadColor;
    var out: [3]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text[1..]) catch return error.BadColor;
    return out;
}

/// Names of hosts, each with a port if it is not the usual one.
fn hosts(a: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, text, ", ");
    while (it.next()) |h| {
        for (h) |b| if (!std.ascii.isAlphanumeric(b) and std.mem.indexOfScalar(u8, "-._:[]", b) == null) return error.BadHost;
        if (out.items.len > 0) try out.append(a, ',');
        for (h) |b| try out.append(a, std.ascii.toLower(b));
    }
    if (out.items.len == 0) return error.BadHost;
    return out.items;
}

pub fn absolute(a: Allocator, path: []const u8) ![]const u8 {
    if (path.len == 0) return error.Unclear;
    if (path[0] == '~' and (path.len == 1 or path[1] == '/')) return std.fs.path.resolve(a, &.{ std.mem.span(std.c.getenv("HOME") orelse return error.NoHome), std.mem.trimStart(u8, path[1..], "/") });
    if (path[0] == '/') return std.fs.path.resolve(a, &.{path});
    var buffer: [4096]u8 = undefined;
    const here = std.c.getcwd(&buffer, buffer.len) orelse return error.NoFolder;
    return std.fs.path.resolve(a, &.{ std.mem.span(@as([*:0]u8, @ptrCast(here))), path });
}

/// The least that still lets the app do something, and that can be given with
/// one press: nothing of the user's.
pub fn usual(of: ?Interface, from: []const u8, offered: bool, given: bool) Provider {
    return switch (of orelse return .none) {
        .files => .own,
        .camera => .none,
        .net => if (from.len > 0) .server else .none,
        // The user ran it, and saw it offer this.
        .program => if (offered) .offered else .none,
        // The same: that is what it was started for.
        .content => if (given) .given else .none,
    };
}

pub fn interfaceOf(w: *const package.Want) ?Interface {
    return std.meta.stringToEnum(Interface, w.interface);
}

/// What the user decided about an app, in `grants.json` of its folder.
pub const Record = struct {
    name: []const u8,
    /// In hexadecimal, or empty.
    key: []const u8 = "",
    from: []const u8 = "",
    /// Of the module that it was decided about.
    hash: []const u8 = "",
    grants: []const Grant = &.{},

    pub const Grant = struct { want: []const u8, interface: []const u8, provider: []const u8 };

    pub fn find(r: *const Record, a: Allocator, w: *const package.Want) ?Provider {
        const of = interfaceOf(w) orelse return null;
        for (r.grants) |g| if (std.mem.eql(u8, g.want, w.name) and std.mem.eql(u8, g.interface, w.interface)) return read(a, of, g.provider) catch null;
        return null;
    }
};

const t = std.testing;

test "ways to say what an app gets" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { Interface, []const u8, Provider };
    for ([_]Case{
        .{ .files, "/tmp/a/../b", .{ .folder = .{ .path = "/tmp/b" } } },
        .{ .files, "folder:/tmp/b,write", .{ .folder = .{ .path = "/tmp/b", .write = true } } },
        .{ .files, "own", .own },
        .{ .camera, "#ff8000", .{ .color = .{ 255, 128, 0 } } },
        .{ .camera, "/a/cat.png", .{ .file = "/a/cat.png" } },
        .{ .camera, "/dev/video7", .{ .device = "/dev/video7" } },
        .{ .camera, "command:make pictures: now", .{ .command = "make pictures: now" } },
        .{ .net, "any", .internet },
        .{ .net, "A.example, b.example:8443", .{ .hosts = "a.example,b.example:8443" } },
        .{ .net, "none", .none },
        .{ .program, "ssh box ./server", .{ .command = "ssh box ./server" } },
        .{ .program, "offered", .offered },
    }) |case| {
        const p = try read(a, case[0], case[1]);
        try t.expect(p.eql(case[2]));
        // Written and read again it is the same.
        try t.expect((try read(a, case[0], try p.write(a))).eql(p));
    }
    try t.expectError(error.OtherKind, read(a, .files, "color:#ffffff"));
    try t.expectError(error.BadColor, read(a, .camera, "#fff"));
    try t.expectError(error.BadHost, read(a, .net, "a b/../c"));
    try t.expectError(error.Unclear, read(a, .files, "own:x"));
    try t.expect(usual(.camera, "a.example", true, true) == .none);
    try t.expect(usual(.net, "", true, true) == .none and usual(.program, "a.example", false, false) == .none);
}
