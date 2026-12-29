//! For apps that are a module (specs/modules.md). The root file has:
//!
//!     const App = struct {
//!         pub fn init(ctx: *vp.module.Context) !App { ... }
//!         pub fn build(app: *App, ui: *vp.ui.Ui) void { ... }
//!         pub fn answered(app: *App, reply: vp.module.Reply) void { ... } // if it asks
//!     };
//!     comptime { vp.module.run(App); }
//!     pub const panic = vp.module.panic;
//!     pub const std_options = vp.module.std_options;
//!
//! A module can do nothing by itself but show its page. For anything else it
//! asks by the names in its `app.json`, and gets an answer later. It cannot
//! tell what is behind a name: a folder may be a new one just for this app, and
//! a camera may be a picture.
const std = @import("std");
const wire = @import("../core/wire.zig");
const types = @import("../core/types.zig");
const ui_mod = @import("ui.zig");
const remote = @import("remote.zig");
const Allocator = std.mem.Allocator;

const outside = struct {
    extern "viewport" fn send(kind: u32, id: u32, at: [*]const u8, len: u32) void;
    extern "viewport" fn now() f64;
    extern "viewport" fn date() f64;
    extern "viewport" fn wake(after: f64) void;
};

const VIEW = 0;
const ASK = 1;
const LOG = 3;

pub const Context = struct {
    gpa: Allocator,
    last: u32 = 0,

    /// Ask for something of `want`, which is a name in `app.json`. `args` is a
    /// struct for what `op` needs, and `data` what goes with it, such as the
    /// contents of a file. The answer has the number that this returns.
    pub fn ask(ctx: *Context, want: []const u8, op: []const u8, args: anytype, data: []const u8) !u32 {
        ctx.last +%= 1;
        const text = try std.json.Stringify.valueAlloc(ctx.gpa, .{ .want = want, .op = op, .with = args }, .{});
        defer ctx.gpa.free(text);
        const all = try ctx.gpa.alloc(u8, 4 + text.len + data.len);
        defer ctx.gpa.free(all);
        std.mem.writeInt(u32, all[0..4], @intCast(text.len), .little);
        @memcpy(all[4..][0..text.len], text);
        @memcpy(all[4 + text.len ..], data);
        outside.send(ASK, ctx.last, all.ptr, @intCast(all.len));
        return ctx.last;
    }

    /// Milliseconds since the start.
    pub fn now(_: *const Context) f64 {
        return outside.now();
    }

    /// Milliseconds since 1970, in UTC. For the user's zone see `Ui.clock`.
    pub fn date(_: *const Context) i64 {
        return @intFromFloat(outside.date());
    }
};

/// Gets a whole file from a want with the interface "content", piece by piece.
pub const File = struct {
    ctx: *Context,
    want: []const u8,
    /// Of the question that is not answered yet.
    id: u32,
    /// Known once `state` is no longer `asked`.
    name: []const u8 = "",
    kind: []const u8 = "",
    size: u64 = 0,
    bytes: std.ArrayList(u8) = .empty,
    state: enum { asked, reading, done, failed } = .asked,

    /// More does not fit into a module.
    pub const MOST = 200 << 20;

    pub fn open(ctx: *Context, want: []const u8) !File {
        return .{ .ctx = ctx, .want = want, .id = try ctx.ask(want, "about", .{}, "") };
    }

    /// Give it every reply. Whether it was for this one.
    pub fn answered(f: *File, r: Reply) bool {
        if (r.id != f.id) return false;
        f.go(r) catch {
            f.state = .failed;
        };
        return true;
    }

    fn go(f: *File, r: Reply) !void {
        const gpa = f.ctx.gpa;
        if (r.failed != null) return error.Refused;
        if (f.state == .asked) {
            const got = try r.as(gpa, struct { name: []const u8, type: []const u8, size: u64 });
            f.name = try gpa.dupe(u8, got.name);
            f.kind = try gpa.dupe(u8, got.type);
            f.size = got.size;
            if (f.size > MOST) return error.TooLarge;
            try f.bytes.ensureTotalCapacityPrecise(gpa, @intCast(f.size));
            f.state = .reading;
        } else {
            try f.bytes.appendSlice(gpa, r.data);
            if (r.data.len == 0 or f.bytes.items.len >= f.size) {
                f.state = .done;
                return;
            }
        }
        f.id = try f.ctx.ask(f.want, "read", .{ .at = f.bytes.items.len, .length = 4 << 20 }, "");
    }
};

pub const Reply = struct {
    id: u32,
    /// Why there is none, in a word: "denied", "missing", "full", ...
    failed: ?[]const u8 = null,
    with: std.json.Value = .null,
    /// Borrowed until `answered` returns, like the rest.
    data: []const u8 = "",

    /// The rest of the answer as a struct of this type.
    pub fn as(reply: Reply, a: Allocator, comptime T: type) !T {
        return std.json.parseFromValueLeaky(T, a, reply.with, .{ .ignore_unknown_fields = true });
    }
};

pub const panic = std.debug.FullPanic(struct {
    fn fail(message: []const u8, _: ?usize) noreturn {
        outside.send(LOG, 0, message.ptr, @intCast(message.len));
        @trap();
    }
}.fail);

/// So that `std.log` goes to whoever runs the module.
pub const std_options: std.Options = .{ .logFn = log };

fn log(comptime level: std.log.Level, comptime scope: @TypeOf(.enum_literal), comptime format: []const u8, args: anytype) void {
    var buffer: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    w.print(level.asText() ++ (if (scope == .default) "" else " (" ++ @tagName(scope) ++ ")") ++ ": " ++ format, args) catch {};
    outside.send(LOG, 0, &buffer, @intCast(w.end));
}

pub fn run(comptime App: type) void {
    const Running = struct {
        const gpa = std.heap.wasm_allocator;
        var ctx: Context = .{ .gpa = gpa };
        var app: App = undefined;
        var host: ui_mod.Host = undefined;
        var session: remote.Session = undefined;
        var buffer: []u8 = &.{};

        fn build(_: *anyopaque, ui: *ui_mod.Ui) void {
            app.build(ui);
        }

        /// Send what there is to send, and say when to go on.
        fn turn(result: anyerror!void) void {
            result catch |err| std.debug.panic("{t}", .{err});
            const out = &session.out;
            if (out.items.len > 0) outside.send(VIEW, 0, out.items.ptr, @intCast(out.items.len));
            out.clearRetainingCapacity();
            if (host.wait()) |ms| outside.wake(ms);
        }

        fn begin() !void {
            app = try App.init(&ctx);
            host = try .init(gpa);
            session = .init(gpa, &host, .{ .width = 0, .height = 0, .time = outside.now() }, &app, build);
            try session.start();
        }

        fn view(bytes: []const u8) !void {
            var at: usize = 0;
            while (at < bytes.len) {
                const header = wire.decodeHeader(bytes[at..]) orelse return error.BadFrame;
                const end = at + wire.HEADER_SIZE + header.length;
                if (end > bytes.len) return error.BadFrame;
                try session.receive(header, bytes[at + wire.HEADER_SIZE .. end]);
                at = end;
            }
        }

        fn answer(id: u32, bytes: []const u8) !void {
            if (!@hasDecl(App, "answered")) return;
            if (bytes.len < 4) return error.BadAnswer;
            const len = std.mem.readInt(u32, bytes[0..4], .little);
            if (len > bytes.len - 4) return error.BadAnswer;
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const with = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), bytes[4..][0..len], .{});
            const failed = if (with == .object) with.object.get("error") else null;
            app.answered(.{ .id = id, .failed = if (failed) |f| (if (f == .string) f.string else "failed") else null, .with = with, .data = bytes[4 + len ..] });
            try session.step(.none, null);
        }

        fn vp_start() callconv(.c) void {
            turn(begin());
        }

        fn vp_buffer(len: u32) callconv(.c) [*]u8 {
            if (buffer.len < len) {
                gpa.free(buffer);
                buffer = &.{};
                buffer = gpa.alloc(u8, @max(len, 4096)) catch @panic("out of memory");
            }
            return buffer.ptr;
        }

        fn vp_receive(kind: u32, id: u32, len: u32) callconv(.c) void {
            session.view.time = outside.now();
            turn(if (kind == VIEW) view(buffer[0..len]) else if (kind == ASK) answer(id, buffer[0..len]));
        }

        fn vp_wake() callconv(.c) void {
            session.view.time = outside.now();
            turn(session.step(.frame, null));
        }
    };
    for (.{ "vp_start", "vp_buffer", "vp_receive", "vp_wake" }) |name| @export(&@field(Running, name), .{ .name = name });
}
