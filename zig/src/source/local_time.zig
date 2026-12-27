//! How far the zone of this computer, or of `TZ`, is ahead of UTC. The system's
//! library knows, with its rules for summer time. Without one it is UTC.
const builtin = @import("builtin");
const std = @import("std");
const data = @import("../core/data.zig");

/// The same start in the C libraries of Linux, macOS and the BSDs.
const Tm = extern struct { sec: c_int, min: c_int, hour: c_int, mday: c_int, mon: c_int, year: c_int, wday: c_int, yday: c_int, isdst: c_int, gmtoff: c_long, zone: ?[*:0]const u8, more: [4]c_long };

extern "c" fn localtime_r(at: *const i64, out: *Tm) ?*Tm;

const known = builtin.link_libc and @sizeOf(c_long) == 8 and builtin.os.tag != .windows;

pub const zone: data.Zone = if (known) offset else null;

fn offset(at: i64) i32 {
    var tm: Tm = undefined;
    return if (localtime_r(&at, &tm) != null) std.math.lossyCast(i32, tm.gmtoff) else 0;
}
