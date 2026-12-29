//! How a thread says that there is news: a byte in a pipe, or a call.
const c = @import("std").c;

pub const Poke = union(enum) {
    pipe: c.fd_t,
    call: *const fn () callconv(.c) void,

    pub fn hit(p: Poke) void {
        switch (p) {
            .pipe => |fd| _ = c.write(fd, "x", 1),
            .call => |f| f(),
        }
    }
};
