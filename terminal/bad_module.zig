//! A module for the tests that does what modules should not. The tests change
//! the letter after "do: " in the file.
extern "viewport" fn send(kind: u32, id: u32, at: usize, len: u32) void;

export var what: [5]u8 = "do: ?".*;
var buffer: [1 << 16]u8 = undefined;
var sum: u32 = 0;

export fn vp_start() void {
    switch (@as(*volatile u8, &what[4]).*) {
        // Never stops.
        'l' => while (true) {
            @as(*volatile u32, &sum).* +%= 1;
        },
        // Sends memory that it does not have.
        'o' => send(0, 0, 0x7fff_0000, 100),
        // Asks for something that cannot be read.
        'a' => send(1, 1, @intFromPtr("\xff\xff\xff\xff"), 4),
        // Shows something that is not a page.
        'v' => send(0, 0, @intFromPtr("not a frame of the protocol at all"), 34),
        // Takes all memory.
        'm' => while (true) {
            if (@wasmMemoryGrow(0, 1024) < 0) @trap();
        },
        // Says that it ended.
        'e' => send(2, 0, @intFromPtr("all is well"), 11),
        else => {},
    }
}
export fn vp_buffer(_: u32) [*]u8 {
    return &buffer;
}
export fn vp_receive(_: u32, _: u32, _: u32) void {}
export fn vp_wake() void {}
