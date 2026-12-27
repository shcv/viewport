//! Requests over the network for an app. curl makes them, with an address that
//! was looked up and checked here, so a name cannot lead to this computer or to
//! what is near it.
const std = @import("std");
const c = std.c;
const Allocator = std.mem.Allocator;
const child = @import("child.zig");
const Provider = @import("grants.zig").Provider;
const Folder = @import("folder.zig").Folder;

pub const Error = error{ Interrupted, Denied, BadRequest, NoHost, Failed, TooLarge, NoProgram, Missing, OutOfMemory };

pub const MOST = 32 << 20;

pub const Request = struct {
    url: []const u8,
    method: []const u8 = "GET",
    headers: []const Header = &.{},

    pub const Header = struct { name: []const u8, value: []const u8 };
};

pub const Answer = struct {
    status: u16 = 200,
    type: []const u8 = "",
    /// Where it is now, if it moved. Nothing follows that by itself.
    location: []const u8 = "",
    data: []const u8 = "",
};

const Place = struct {
    secure: bool,
    host: []const u8,
    port: u16,
    path: []const u8,

    fn is(p: Place, named: []const u8) bool {
        const colon = std.mem.lastIndexOfScalar(u8, named, ':');
        const with_port = colon != null and !std.mem.endsWith(u8, named, "]") and (named[0] == '[' or std.mem.count(u8, named, ":") == 1);
        const host = if (with_port) named[0..colon.?] else named;
        const port = if (with_port) std.fmt.parseInt(u16, named[colon.? + 1 ..], 10) catch return false else @as(u16, if (p.secure) 443 else 80);
        return p.port == port and std.ascii.eqlIgnoreCase(p.host, host);
    }
};

fn placeOf(a: Allocator, url: []const u8) Error!Place {
    if (url.len > 8192) return error.BadRequest;
    for (url) |b| if (b <= 0x20 or b >= 0x7f) return error.BadRequest;
    const uri = std.Uri.parse(url) catch return error.BadRequest;
    const secure = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (!secure and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.BadRequest;
    if (uri.user != null or uri.password != null) return error.BadRequest;
    const host = (uri.host orelse return error.BadRequest).percent_encoded;
    if (host.len == 0 or host.len > 253 or host[0] == '-') return error.BadRequest;
    // Nothing that this and curl could read in two ways.
    for (host, 0..) |b, i| if (!std.ascii.isAlphanumeric(b) and b != '-' and b != '.' and b != '_' and !(host[0] == '[' and (b == ':' or (b == '[' and i == 0) or (b == ']' and i == host.len - 1)))) return error.BadRequest;
    return .{
        .secure = secure,
        .host = try std.ascii.allocLowerString(a, host),
        .port = uri.port orelse if (secure) 443 else 80,
        .path = uri.path.percent_encoded,
    };
}

/// What this is in "https://app.example:8443/x": "app.example:8443". An app
/// that was loaded from there may talk to it.
pub fn server(a: Allocator, url: []const u8) Error![]const u8 {
    const p = try placeOf(a, url);
    if (p.port == @as(u16, if (p.secure) 443 else 80)) return p.host;
    return std.fmt.allocPrint(a, "{s}:{d}", .{ p.host, p.port });
}

/// This computer, or another one by its number, only counts if a person
/// named exactly that.
fn literal(host: []const u8) bool {
    if (std.mem.eql(u8, host, "localhost") or host[0] == '[') return true;
    for (host) |b| if (!std.ascii.isDigit(b) and b != '.') return false;
    return true;
}

pub fn fetch(a: Allocator, p: Provider, from: []const u8, r: Request, body: []const u8, stopped: ?c.fd_t) Error!Answer {
    const place = try placeOf(a, r.url);
    const near = switch (p) {
        .server => near: {
            if (from.len == 0 or !place.is(from)) return error.Denied;
            break :near literal(place.host);
        },
        .hosts => |all| near: {
            var it = std.mem.splitScalar(u8, all, ',');
            while (it.next()) |h| if (place.is(h)) break :near literal(place.host);
            return error.Denied;
        },
        .internet => false,
        .replies => |dir| return recorded(a, dir, place),
        else => return error.Denied,
    };
    // Others on the way could read and change it.
    if (!place.secure and !near) return error.Denied;
    return get(a, place, near, r, body, stopped);
}

fn get(a: Allocator, place: Place, near: bool, r: Request, body: []const u8, stopped: ?c.fd_t) Error!Answer {
    if (r.method.len == 0 or r.method.len > 16 or r.headers.len > 64) return error.BadRequest;
    for (r.method) |b| if (!std.ascii.isUpper(b)) return error.BadRequest;
    const address = try lookUp(a, place, near);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{
        "curl",           "-q",                                                                                                 "-sS",       "--globoff",                                "--path-as-is",
        "--noproxy",      "*",                                                                                                  "--proto",   if (place.secure) "=https" else "=http",    "--max-redirs",
        "0",              "--max-time",                                                                                         "60",        "--connect-timeout",                        "15",
        "--max-filesize", std.fmt.comptimePrint("{d}", .{MOST}),                                                                "--resolve", try std.fmt.allocPrint(a, "{s}:{d}:{s}", .{ place.host, place.port, address }), "-A",
        "viewport",       "-w",                                                                                                 "\n%{http_code}\t%{content_type}\t%{redirect_url}",
    });
    if (std.mem.eql(u8, r.method, "HEAD")) try argv.append(a, "-I") else try argv.appendSlice(a, &.{ "-X", r.method });
    for (r.headers) |h| {
        if (h.name.len == 0 or h.value.len > 8192) return error.BadRequest;
        for (h.name) |b| if (!std.ascii.isAlphanumeric(b) and b != '-') return error.BadRequest;
        for (h.value) |b| if (b < 0x20 or b == 0x7f) return error.BadRequest;
        // Where it goes is said by the address alone.
        for ([_][]const u8{ "host", "connection", "transfer-encoding", "content-length" }) |bad| if (std.ascii.eqlIgnoreCase(h.name, bad)) return error.BadRequest;
        try argv.appendSlice(a, &.{ "-H", try std.fmt.allocPrint(a, "{s}: {s}", .{ h.name, h.value }) });
    }
    if (body.len > 0) try argv.appendSlice(a, &.{ "--data-binary", "@-" });
    try argv.appendSlice(a, &.{ "--url", r.url });
    var p = child.Child.start(a, argv.items, .{ .silent = true }) catch |err| return switch (err) {
        error.NoProgram => error.NoProgram,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Failed,
    };
    // It reads all of it before it answers.
    child.writeAll(p.in, body) catch {};
    p.finish();
    const all = child.readRest(a, p.out, MOST + 32 * 1024, stopped) catch |err| {
        p.kill();
        return switch (err) {
            error.TooLarge => error.TooLarge,
            error.Interrupted => error.Interrupted,
            else => error.Failed,
        };
    };
    const code = p.wait() orelse return error.Failed;
    if (code == 63) return error.TooLarge;
    if (code != 0) return error.Failed;
    const end = std.mem.lastIndexOfScalar(u8, all, '\n') orelse return error.Failed;
    var parts = std.mem.splitScalar(u8, all[end + 1 ..], '\t');
    return .{
        .status = std.fmt.parseInt(u16, parts.first(), 10) catch return error.Failed,
        .type = parts.next() orelse "",
        .location = parts.next() orelse "",
        .data = all[0..end],
    };
}

/// The addresses that it may have, as curl wants them.
fn lookUp(a: Allocator, place: Place, near: bool) Error![]const u8 {
    const bare = std.mem.trim(u8, place.host, "[]");
    const name = try a.dupeZ(u8, bare);
    var hints: c.addrinfo = std.mem.zeroes(c.addrinfo);
    hints.socktype = c.SOCK.STREAM;
    var list: ?*c.addrinfo = null;
    if (@intFromEnum(c.getaddrinfo(name, null, &hints, &list)) != 0) return error.NoHost;
    defer if (list) |l| c.freeaddrinfo(l);
    var blocked = false;
    var out: std.ArrayList(u8) = .empty;
    var it = list;
    while (it) |e| : (it = e.next) {
        const sa = e.addr orelse continue;
        switch (sa.family) {
            c.AF.INET => {
                const b: [4]u8 = @bitCast(@as(*const c.sockaddr.in, @ptrCast(@alignCast(sa))).addr);
                if (!near and !public4(b)) {
                    blocked = true;
                    continue;
                }
                if (out.items.len > 0) try out.append(a, ',');
                try out.print(a, "{d}.{d}.{d}.{d}", .{ b[0], b[1], b[2], b[3] });
            },
            c.AF.INET6 => {
                const b = @as(*const c.sockaddr.in6, @ptrCast(@alignCast(sa))).addr;
                if (!near and !public6(b)) {
                    blocked = true;
                    continue;
                }
                if (out.items.len > 0) try out.append(a, ',');
                try out.append(a, '[');
                for (0..8) |i| try out.print(a, "{s}{x}", .{ if (i > 0) ":" else "", std.mem.readInt(u16, b[i * 2 ..][0..2], .big) });
                try out.append(a, ']');
            },
            else => {},
        }
    }
    if (out.items.len > 0) return out.items;
    return if (blocked) error.Denied else error.NoHost;
}

/// Not of this computer, a network near it, or a special purpose.
fn public4(b: [4]u8) bool {
    return switch (b[0]) {
        0, 10, 127 => false,
        100 => b[1] & 0xc0 != 64,
        169 => b[1] != 254,
        172 => b[1] & 0xf0 != 16,
        192 => !(b[1] == 168 or (b[1] == 0 and (b[2] == 0 or b[2] == 2)) or (b[1] == 88 and b[2] == 99)),
        198 => !(b[1] & 0xfe == 18 or (b[1] == 51 and b[2] == 100)),
        203 => !(b[1] == 0 and b[2] == 113),
        else => b[0] < 224,
    };
}

fn public6(b: [16]u8) bool {
    if (b[0] & 0xe0 != 0x20) return false;
    // Some of these have another address in them, or are for examples.
    if (b[0] == 0x20 and b[1] == 0x02) return false;
    return !(b[0] == 0x20 and b[1] == 0x01 and ((b[2] == 0 and b[3] == 0) or (b[2] == 0x0d and b[3] == 0xb8)));
}

/// The file HOST/PATH in a folder, for trying an app without a network.
fn recorded(a: Allocator, dir: []const u8, place: Place) Error!Answer {
    var folder = Folder.open(dir, false) catch return error.Missing;
    defer folder.close();
    const path = std.mem.trim(u8, place.path, "/");
    const file = try std.fmt.allocPrint(a, "{s}/{s}", .{ place.host, if (path.len == 0) "index" else path });
    return .{ .data = folder.read(a, file) catch return .{ .status = 404 } };
}

const t = std.testing;

test "where an app may go" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "";
    // Refused before anything is looked up or started.
    const Case = struct { Provider, []const u8 };
    for ([_]Case{
        .{ .none, "https://app.example/" },
        .{ .server, "https://other.example/" },
        .{ .server, "https://app.example:444/" },
        .{ .server, "http://app.example/" },
        .{ .{ .hosts = "a.example,b.example:81" }, "https://b.example/" },
        .{ .{ .hosts = "a.example" }, "https://xa.example/" },
        .{ .internet, "http://a.example/" },
        .{ .internet, "https://127.0.0.1/" },
        .{ .internet, "https://localhost/" },
        .{ .internet, "https://2130706433/" },
        .{ .internet, "https://[::1]/" },
        .{ .internet, "https://[::ffff:10.0.0.1]/" },
    }) |case| if (fetch(a, case[0], "app.example", .{ .url = case[1] }, body, null)) |_| {
        std.debug.print("{s}\n", .{case[1]});
        return error.Allowed;
    } else |err| switch (err) {
        error.Denied, error.BadRequest, error.NoHost => {},
        else => return err,
    };
    for ([_][]const u8{ "file:///etc/passwd", "https://a@b.example/", "https://", "https://-x/", "https://a b/", "https://a.example\\@b/", "x" }) |bad| try t.expectError(error.BadRequest, fetch(a, .internet, "", .{ .url = bad }, body, null));
    for ([_][4]u8{ .{ 10, 1, 1, 1 }, .{ 127, 0, 0, 1 }, .{ 100, 64, 0, 1 }, .{ 169, 254, 169, 254 }, .{ 172, 31, 0, 1 }, .{ 192, 168, 1, 1 }, .{ 0, 0, 0, 0 }, .{ 255, 255, 255, 255 }, .{ 224, 0, 0, 1 } }) |b| try t.expect(!public4(b));
    for ([_][4]u8{ .{ 8, 8, 8, 8 }, .{ 172, 32, 0, 1 }, .{ 100, 128, 0, 1 }, .{ 192, 167, 1, 1 } }) |b| try t.expect(public4(b));
    try t.expectEqualStrings("app.example:8443", try server(a, "https://App.example:8443/x.wasm"));
    try t.expectEqualStrings("app.example", try server(a, "https://app.example/x.wasm"));
}

test "a request to a server that the user named" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const listener = c.socket(c.AF.INET, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0);
    defer _ = c.close(listener);
    var at: c.sockaddr.in = .{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    try t.expect(c.bind(listener, @ptrCast(&at), @sizeOf(c.sockaddr.in)) == 0 and c.listen(listener, 1) == 0);
    var len: c.socklen_t = @sizeOf(c.sockaddr.in);
    _ = c.getsockname(listener, @ptrCast(&at), &len);
    const port = std.mem.bigToNative(u16, at.port);
    const Server = struct {
        var got: [4096]u8 = undefined;
        var size: usize = 0;
        fn run(fd: c.fd_t) void {
            const conn = c.accept(fd, null, null);
            defer _ = c.close(conn);
            while (!std.mem.endsWith(u8, got[0..size], "hello")) {
                const n = c.read(conn, got[size..].ptr, got.len - size);
                if (n <= 0) return;
                size += @intCast(n);
            }
            const out = "HTTP/1.1 201 Made\r\nContent-Type: text/x\r\nContent-Length: 6\r\nConnection: close\r\n\r\nan\tsw\n";
            _ = c.write(conn, out, out.len);
        }
    };
    const thread = try std.Thread.spawn(.{}, Server.run, .{listener});
    const url = try std.fmt.allocPrint(a, "http://localhost:{d}/p?q=1", .{port});
    // Not the internet, even if everything there is allowed.
    try t.expectError(error.Denied, fetch(a, .internet, "", .{ .url = url }, "", null));
    const answer = fetch(a, .{ .hosts = try std.fmt.allocPrint(a, "localhost:{d}", .{port}) }, "", .{ .url = url, .method = "POST", .headers = &.{.{ .name = "X-One", .value = "1" }} }, "hello", null) catch |err| {
        if (err == error.NoProgram) return error.SkipZigTest;
        return err;
    };
    thread.join();
    try t.expectEqual(201, answer.status);
    try t.expectEqualStrings("text/x", answer.type);
    try t.expectEqualStrings("an\tsw\n", answer.data);
    try t.expect(std.mem.startsWith(u8, Server.got[0..Server.size], "POST /p?q=1 HTTP/1.1\r\n"));
    try t.expect(std.mem.indexOf(u8, Server.got[0..Server.size], "X-One: 1\r\n") != null);
}
