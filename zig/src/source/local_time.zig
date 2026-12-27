//! The reader's clock: the zone of this computer, or of `TZ`, or one from the
//! settings. The system's library knows the rules for summer time. Without one
//! it is UTC.
const builtin = @import("builtin");
const std = @import("std");
const data = @import("../core/data.zig");
const slots = @import("../core/slots.zig");

/// The same start in the C libraries of Linux, macOS and the BSDs.
const Tm = extern struct { sec: c_int, min: c_int, hour: c_int, mday: c_int, mon: c_int, year: c_int, wday: c_int, yday: c_int, isdst: c_int, gmtoff: c_long, zone: ?[*:0]const u8, more: [4]c_long };

extern "c" fn localtime_r(at: *const i64, out: *Tm) ?*Tm;
extern "c" fn tzset() void;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, over: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const known = builtin.link_libc and @sizeOf(c_long) == 8 and builtin.os.tag != .windows;

var clock: data.Clock = .{ .ahead = offset };
pub const zone: data.Zone = if (known) &clock else null;

fn offset(at: i64) i32 {
    if (!known) return 0;
    var tm: Tm = undefined;
    return if (localtime_r(&at, &tm) != null) std.math.lossyCast(i32, tm.gmtoff) else 0;
}

pub fn minutesNow() i32 {
    if (!known) return 0;
    var now: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &now);
    return @divTrunc(offset(now.sec), 60);
}

/// `TZ` as it was before `choose`, for programs that this one starts.
pub var before: ?[:0]const u8 = null;
var kept: [64:0]u8 = undefined;
var chosen: [128:0]u8 = undefined;
var changed = false;

/// What the user prefers. Null for a zone is that of the system. Call it from
/// the thread that shows times.
pub fn choose(name: ?[]const u8, twelve: bool) !void {
    clock.twelve = twelve;
    if (!known) return;
    if (!changed) if (std.c.getenv("TZ")) |old| {
        before = std.fmt.bufPrintSentinel(&kept, "{s}", .{std.mem.span(old)}, 0) catch null;
    };
    if (name) |n| {
        if (!exists(n)) return error.NoSuchZone;
        // With its folder: a C library may look for them in another one.
        const text = try std.fmt.bufPrintSentinel(&chosen, ":" ++ PLACE ++ "{s}", .{n}, 0);
        _ = setenv("TZ", text, 1);
        changed = true;
    } else if (changed) {
        if (before) |old| _ = setenv("TZ", old, 1) else _ = unsetenv("TZ");
        changed = false;
    }
    tzset();
}

const PLACE = "/usr/share/zoneinfo/";

fn exists(name: []const u8) bool {
    if (name.len == 0 or name.len > 60 or name[0] == '/' or std.mem.indexOf(u8, name, "..") != null) return false;
    var buffer: [128]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buffer, PLACE ++ "{s}", .{name}, 0) catch return false;
    return std.c.access(path, 0) == 0;
}

/// Its name, such as "Europe/Berlin". Null if the system does not say.
pub fn nameOf(buffer: *[128]u8) ?[]const u8 {
    if (!known) return null;
    if (std.c.getenv("TZ")) |v| {
        const all = std.mem.trimStart(u8, std.mem.span(v), ":");
        const own = if (std.mem.startsWith(u8, all, PLACE)) all[PLACE.len..] else all;
        if (exists(own)) return own;
        if (own.len > 0) return null;
    }
    const n = std.c.readlink("/etc/localtime", buffer, buffer.len);
    if (n <= 0) return null;
    const path = buffer[0..@intCast(n)];
    const at = std.mem.indexOf(u8, path, "zoneinfo/") orelse return null;
    return path[at + "zoneinfo/".len ..];
}

test "a zone from the settings" {
    if (!known or !exists("Asia/Kolkata")) return error.SkipZigTest;
    const first = offset(1798331465);
    try choose("Asia/Kolkata", true);
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Asia/Kolkata", nameOf(&buffer).?);
    try std.testing.expectEqual(330, minutesNow());
    // With summer time, by its rules for years to come.
    try choose("Europe/Berlin", false);
    try std.testing.expectEqual(3600, offset(1798331465));
    try std.testing.expectEqual(7200, offset(1798331465 + 200 * 86400));
    try std.testing.expectError(error.NoSuchZone, choose("Europe/Nowhere", false));
    try choose(null, false);
    try std.testing.expectEqual(first, offset(1798331465));
}
